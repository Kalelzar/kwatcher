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
const cache = @import("cache.zig");

fn Node(comptime Data: type) type {
    return struct {
        data: Data,
        expires_at: u64,
        pub fn underlying(self: @This()) Data {
            return self.data;
        }
    };
}

pub fn Context(
    comptime StorageContextType: anytype,
    comptime Exp: cache.Expiration,
) *const fn (type) type {
    const H = struct {
        pub fn f(comptime Data: type) type {
            return struct {
                pub const id = StorageContext.id ++ ":ttl";
                pub const data_ownership = StorageContext.data_ownership;
                pub const key_type = StorageContext.key_type;
                const StorageContext = StorageContextType(DataType);
                const DataType = Node(Data);

                name: []const u8,
                buf: StorageContext,
                /// Clock source for expirations (monotonic `.awake`, like the old Timer).
                io: std.Io,
                allocator: std.mem.Allocator,

                /// Seconds on the monotonic clock; expirations are relative to this.
                fn nowSeconds(self: *@This()) u64 {
                    const ns = std.Io.Clock.awake.now(self.io).toNanoseconds();
                    return @intCast(@divTrunc(ns, std.time.ns_per_s));
                }

                inline fn touch(self: *@This(), node: *DataType, time: u64) void {
                    _ = self;
                    switch (Exp) {
                        .absolute, .unlimited => {},
                        .sliding => |r| node.expires_at = time + r,
                    }
                }

                pub inline fn ensure(self: *@This(), size: usize) !void {
                    return self.buf.ensure(size);
                }

                pub inline fn len(self: *@This()) usize {
                    return self.buf.len();
                }

                pub fn cacheMetrics(self: *@This()) *cache.metrics.State {
                    return self.buf.cacheMetrics();
                }

                pub inline fn remove(self: *@This(), key: u64) bool {
                    return self.buf.remove(key);
                }

                pub fn get(self: *@This(), key: u64) !?Data {
                    const cached = try self.buf.getPtr(key);
                    if (cached == null) return null;

                    const v = cached.?;

                    const time = self.nowSeconds();

                    if (v.expires_at < time) {
                        if (self.buf.remove(key)) {
                            // TODO: deinit the value if needed.
                        }
                        return null;
                    }

                    self.touch(v, time);

                    return v.data;
                }

                pub fn getPtr(self: *@This(), key: u64) !?*Data {
                    const cached = try self.buf.getPtr(key);
                    if (cached == null) return null;

                    const v = cached.?;

                    const time = self.nowSeconds();

                    if (v.expires_at < time) {
                        if (self.buf.remove(key)) {
                            // TODO: deinit the value if needed.
                        }
                        return null;
                    }

                    self.touch(v, time);

                    return &v.data;
                }

                pub inline fn put(self: *@This(), key: u64, data: Data) !void {
                    return self.putBorrowed(key, data);
                }

                pub fn putBorrowed(self: *@This(), key: u64, data: Data) !void {
                    const v: DataType = .{
                        .data = data,
                        .expires_at = switch (Exp) {
                            .absolute, .sliding => |r| self.nowSeconds() + r,
                            .unlimited => @compileError("Cannot construct a TTL context with unlimited time-to-live"),
                        },
                    };

                    return self.buf.putBorrowed(
                        key,
                        v,
                    );
                }

                pub fn init(io: std.Io, allocator: std.mem.Allocator, name: []const u8) @This() {
                    return .{
                        .name = name,
                        .buf = .init(io, allocator, name),
                        .allocator = allocator,
                        .io = io,
                    };
                }

                pub fn deinit(self: *@This()) void {
                    self.buf.deinit();
                }
            };
        }
    };

    return H.f;
}

test "ttl context stamps expirations from the Io clock" {
    // Regression: this context used std.time.Timer, which 0.17 removed, and
    // no test instantiated it, so `.expiration(...)` caches broke every app
    // that used one.
    const Mem = @import("memory_cache.zig").Context;
    const Ttl = comptime Context(Mem, .{ .sliding = 60 })(u32);
    var ctx = Ttl.init(std.testing.io, std.testing.allocator, "ttl-test");
    defer ctx.deinit();
    try ctx.put(7, 42);
    try std.testing.expectEqual(@as(?u32, 42), try ctx.get(7));
    try std.testing.expectEqual(@as(?u32, null), try ctx.get(8));
    const node = (try ctx.buf.getPtr(7)).?;
    try std.testing.expect(node.expires_at >= 60);
    if (cache.metrics.enabled) try std.testing.expectEqual(1, ctx.cacheMetrics().snapshot().entries);
    node.expires_at = ctx.nowSeconds() -| 1;
    if (ctx.nowSeconds() > 0) {
        try std.testing.expectEqual(null, try ctx.get(7));
        if (cache.metrics.enabled) try std.testing.expectEqual(0, ctx.cacheMetrics().snapshot().entries);
    }
}
