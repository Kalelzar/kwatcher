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
const CorrelationID = @import("../correlation.zig").CorrelationID;
pub const metrics_enabled = @import("build_config").enable_metrics;

pub const PoolAllocator = struct {
    /// Names must outlive the pool. `route` supplies comptime strings.
    pub const Operation = struct {
        id: u32,
        name: []const u8 = "runtime",
        /// `<kind>:<key>:<route>`; the persistent allocator tag of the route.
        tag: []const u8 = "runtime",

        pub fn route(comptime client: []const u8, comptime kind: []const u8, comptime driver: []const u8, comptime id: []const u8) Operation {
            return .{
                .id = comptime CorrelationID.opHash(client, driver, id),
                .name = client ++ ":" ++ driver ++ ":" ++ id,
                .tag = kind ++ ":" ++ driver ++ ":" ++ id,
            };
        }
    };

    pub const Usage = struct {
        name: []const u8,
        total_bytes: u64 = 0,
        largest_bytes: usize = 0,
        count: u64 = 0,
    };

    const Metrics = struct {
        // A separate optional key keeps operation zero distinct from unattributed.
        routes: std.AutoHashMapUnmanaged(?u32, Usage) = .{},
        dropped_samples: u64 = 0,
    };

    metrics: if (metrics_enabled) Metrics else void = if (metrics_enabled) .{} else {},
    io: std.Io,
    underlying: std.mem.Allocator,
    free: std.ArrayList(*Block),
    used: std.ArrayList(*Block),
    mutex: std.Io.Mutex = .init,

    pub fn init(io: std.Io, allocator: std.mem.Allocator) PoolAllocator {
        return .{
            .io = io,
            .underlying = allocator,
            .free = .empty,
            .used = .empty,
        };
    }

    pub fn suballocator(self: *PoolAllocator) !std.mem.Allocator {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const next = self.free.pop();
        if (next) |b| {
            self.used.appendAssumeCapacity(b);
            return b.allocator();
        }

        const new_block = try self.underlying.create(Block);
        errdefer self.underlying.destroy(new_block);
        new_block.* = .{
            .len = 0,
            .page = try self.underlying.alloc(u8, 2 * std.heap.page_size_max),
        };
        errdefer self.underlying.free(new_block.page);
        try self.used.append(self.underlying, new_block);
        try self.free.ensureTotalCapacity(self.underlying, self.used.capacity);
        return new_block.allocator();
    }

    /// FIXME: This doesn't currently work because we create a block of a weird size and then the regular creation will lease that block out instead of the normal one.
    /// This needs whole lot more piping.
    pub fn suballocatorCustom(self: *PoolAllocator, size: usize) !std.mem.Allocator {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const next = self.free.pop();
        if (next) |b| {
            self.used.appendAssumeCapacity(b);
            return b.allocator();
        }

        const new_block = try self.underlying.create(Block);
        errdefer self.underlying.destroy(new_block);
        new_block.* = .{
            .len = 0,
            .page = try self.underlying.alloc(u8, size),
        };
        errdefer self.underlying.free(new_block.page);
        try self.used.append(self.underlying, new_block);
        try self.free.ensureTotalCapacity(self.underlying, self.used.capacity);
        return new_block.allocator();
    }

    /// First owner wins until reset returns this lease to the pool.
    /// Foreign/non-live allocators are rejected without dereferencing their context.
    pub fn identify(self: *PoolAllocator, alloc: std.mem.Allocator, operation: Operation) !void {
        if (!metrics_enabled) return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.used.items) |block| {
            if (alloc.ptr == @as(*anyopaque, @ptrCast(block)) and alloc.vtable == block.allocator().vtable) {
                if (block.owner == null) block.owner = operation;
                return;
            }
        }
        return error.InvalidAllocator;
    }

    /// Called with the pool mutex held, before a counter is cleared or destroyed.
    fn sample(self: *PoolAllocator, block: *Block) void {
        if (!metrics_enabled) return;
        const key: ?u32 = if (block.owner) |owner| owner.id else null;
        const entry = self.metrics.routes.getOrPut(self.underlying, key) catch {
            self.metrics.dropped_samples += 1;
            return;
        };
        if (!entry.found_existing) entry.value_ptr.* = .{
            .name = if (block.owner) |owner| owner.name else "unattributed",
        };
        entry.value_ptr.total_bytes += block.len;
        entry.value_ptr.largest_bytes = @max(entry.value_ptr.largest_bytes, block.len);
        entry.value_ptr.count += 1;
    }

    fn report(self: *PoolAllocator) void {
        if (!metrics_enabled) return;
        std.debug.print("Pool memory metrics ({x}): total_bytes largest_bytes count\n", .{@intFromPtr(self)});
        var entries = self.metrics.routes.iterator();
        while (entries.next()) |entry| {
            const usage = entry.value_ptr;
            if (entry.key_ptr.*) |id| {
                std.debug.print("  {s} [0x{x:0>8}] {d} {d} {d}\n", .{ usage.name, id, usage.total_bytes, usage.largest_bytes, usage.count });
            } else {
                std.debug.print("  unattributed {d} {d} {d}\n", .{ usage.total_bytes, usage.largest_bytes, usage.count });
            }
        }
        if (self.metrics.dropped_samples != 0)
            std.debug.print("  dropped_samples: {d}\n", .{self.metrics.dropped_samples});
    }

    /// Rewinds a leased suballocator for reuse without returning it to the pool.
    /// The caller keeps the lease; everything allocated from it so far is invalidated.
    pub fn recycle(self: *PoolAllocator, alloc: std.mem.Allocator) !std.mem.Allocator {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const block: *Block = @ptrCast(@alignCast(alloc.ptr));

        for (self.used.items) |item| {
            if (item == block) {
                self.sample(block);
                block.len = 0;
                return alloc;
            }
        }

        return error.InvalidAllocator;
    }

    pub fn reset(self: *PoolAllocator, alloc: std.mem.Allocator) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const block: *Block = @ptrCast(@alignCast(alloc.ptr));

        for (self.used.items, 0..) |item, i| {
            if (item == block) {
                const b = self.used.swapRemove(i);
                self.sample(b);
                if (metrics_enabled) b.owner = null;
                b.len = 0;
                self.free.appendAssumeCapacity(b);
                return;
            }
        }

        return error.InvalidAllocator;
    }

    pub fn deinit(self: *PoolAllocator) void {
        // WARNING: This does not wait for users to be done with their allocator before freeing
        // This can and will segfault in multithreaded scenarios at shutdown.
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (metrics_enabled) {
            for (self.used.items) |b| self.sample(b);
            self.report();
            self.metrics.routes.deinit(self.underlying);
        }

        for (self.free.items) |b| {
            self.underlying.free(b.page);
            self.underlying.destroy(b);
        }
        self.free.deinit(self.underlying);

        for (self.used.items) |b| {
            self.underlying.free(b.page);
            self.underlying.destroy(b);
        }
        self.used.deinit(self.underlying);
    }

    const Block = struct {
        owner: if (metrics_enabled) ?Operation else void = if (metrics_enabled) null else {},
        page: []u8,
        len: usize = 0,

        pub fn allocator(self: *Block) std.mem.Allocator {
            return .{
                .ptr = @ptrCast(@alignCast(self)),
                .vtable = &.{
                    .alloc = Block.alloc,
                    .resize = Block.resize,
                    .remap = Block.remap,
                    .free = Block.free,
                },
            };
        }

        pub fn alloc(
            ptr: *anyopaque,
            len: usize,
            alignment: std.mem.Alignment,
            ret_addr: usize,
        ) ?[*]u8 {
            _ = ret_addr;
            const self: *Block = @ptrCast(@alignCast(ptr));
            const available = alignment.forward(@intFromPtr(self.page.ptr) + self.len);
            const offset = available - @intFromPtr(self.page.ptr);
            if (offset + len > self.page.len) return null;
            self.len = offset + len;
            return self.page[offset .. offset + len].ptr;
        }

        pub fn resize(_: *anyopaque, memory: []u8, _: std.mem.Alignment, new_len: usize, _: usize) bool {
            return memory.len >= new_len;
        }

        pub fn remap(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            if (memory.len >= new_len) return memory.ptr;
            const self: *Block = @ptrCast(@alignCast(ptr));

            const addr = @intFromPtr(self.page.ptr) + self.len - memory.len;
            if (addr == @intFromPtr(memory.ptr)) {
                // Expand in-place.
                const extra = new_len - memory.len;
                if (self.len + extra > self.page.len) return null;
                self.len += extra;
                return memory.ptr;
            } else {
                const buffer = alloc(ptr, new_len, alignment, ret_addr);
                if (buffer != null) {
                    @memmove(buffer.?, memory);
                }
                return buffer;
            }
        }

        pub fn free(ptr: *anyopaque, memory: []u8, _: std.mem.Alignment, _: usize) void {
            const self: *Block = @ptrCast(@alignCast(ptr));
            const addr = @intFromPtr(self.page.ptr) + self.len - memory.len;
            if (addr == @intFromPtr(memory.ptr)) {
                // Shrink in-place
                self.len -= memory.len;
            }
        }
    };
};

test "recycle rewinds the block but keeps the lease" {
    var pool = PoolAllocator.init(std.testing.io, std.testing.allocator);
    defer pool.deinit();

    const lease = try pool.suballocator();
    _ = try lease.alloc(u8, 128);

    const recycled = try pool.recycle(lease);
    try std.testing.expectEqual(@intFromPtr(lease.ptr), @intFromPtr(recycled.ptr));
    try std.testing.expectEqual(1, pool.used.items.len);
    try std.testing.expectEqual(0, pool.free.items.len);

    const block: *PoolAllocator.Block = @ptrCast(@alignCast(recycled.ptr));
    try std.testing.expectEqual(0, block.len);

    // The lease is still valid and still ours: returning it hands the block back.
    try pool.reset(recycled);
    try std.testing.expectEqual(0, pool.used.items.len);
    try std.testing.expectEqual(1, pool.free.items.len);
}

test "recycle rejects an allocator that is not a live lease" {
    var pool = PoolAllocator.init(std.testing.io, std.testing.allocator);
    defer pool.deinit();

    const lease = try pool.suballocator();
    try pool.reset(lease);

    try std.testing.expectError(error.InvalidAllocator, pool.recycle(lease));
}

test "metrics count intervals, retain first owner, and clear returned ownership" {
    if (!metrics_enabled) return error.SkipZigTest;
    var pool = PoolAllocator.init(std.testing.io, std.testing.allocator);
    defer pool.deinit();
    const a = comptime PoolAllocator.Operation.route("test", "http", "http", "a");
    const b = comptime PoolAllocator.Operation.route("test", "http", "http", "b");
    var lease = try pool.suballocator();
    _ = try lease.alloc(u8, 10); // Setup before the route is known counts too.
    try pool.identify(lease, a);
    try pool.identify(lease, b);
    _ = try lease.alloc(u8, 20);
    lease = try pool.recycle(lease);
    const freed = try lease.alloc(u8, 7);
    lease.free(freed); // Sample the current bump counter, not a high-water mark.
    try pool.reset(lease);
    const usage = pool.metrics.routes.get(a.id).?;
    try std.testing.expectEqual(30, usage.total_bytes);
    try std.testing.expectEqual(30, usage.largest_bytes);
    try std.testing.expectEqual(2, usage.count);
    try std.testing.expect(pool.metrics.routes.get(b.id) == null);
    try std.testing.expectError(error.InvalidAllocator, pool.reset(lease));
    try std.testing.expectError(error.InvalidAllocator, pool.identify(lease, b));
    lease = try pool.suballocator();
    try pool.identify(lease, b);
    _ = try lease.alloc(u8, 11);
    try pool.reset(lease);
    try std.testing.expectEqual(11, pool.metrics.routes.get(b.id).?.total_bytes);
    lease = try pool.suballocator();
    try pool.reset(lease);
    try std.testing.expectEqual(1, pool.metrics.routes.get(null).?.count);
    try std.testing.expectEqual(0, pool.metrics.routes.get(null).?.total_bytes);
}

test "metrics reject foreign allocators and distinguish operation zero" {
    if (!metrics_enabled) return error.SkipZigTest;
    var pool = PoolAllocator.init(std.testing.io, std.testing.allocator);
    defer pool.deinit();
    try std.testing.expectError(error.InvalidAllocator, pool.identify(std.testing.allocator, .{ .id = 0 }));
    const lease = try pool.suballocatorCustom(256);
    try pool.identify(lease, .{ .id = 0 });
    try pool.reset(lease);
    try pool.reset(try pool.suballocator());
    try std.testing.expectEqual(2, pool.metrics.routes.count());
}

test "metrics allocation failure does not prevent returning a block" {
    if (!metrics_enabled) return error.SkipZigTest;
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var pool = PoolAllocator.init(std.testing.io, failing.allocator());
    defer pool.deinit();
    const lease = try pool.suballocator();
    _ = try lease.alloc(u8, 8);
    failing.fail_index = failing.alloc_index;
    try pool.reset(lease);
    try std.testing.expectEqual(1, pool.metrics.dropped_samples);
    try std.testing.expectEqual(0, pool.used.items.len);
    try std.testing.expectEqual(1, pool.free.items.len);
    failing.fail_index = std.math.maxInt(usize);
    const next = try pool.suballocator();
    try pool.reset(next);
    try std.testing.expectEqual(1, pool.metrics.routes.get(null).?.count);
}

test "metrics serialize concurrent lease returns" {
    if (!metrics_enabled) return error.SkipZigTest;
    var pool = PoolAllocator.init(std.testing.io, std.testing.allocator);
    defer pool.deinit();
    const Worker = struct {
        fn run(p: *PoolAllocator) void {
            for (0..50) |_| {
                const lease = p.suballocator() catch @panic("lease failed");
                p.identify(lease, .{ .id = 42, .name = "concurrent" }) catch unreachable;
                _ = lease.alloc(u8, 16) catch unreachable;
                p.reset(lease) catch unreachable;
            }
        }
    };
    var threads: [4]std.Thread = undefined;
    var started: usize = 0;
    defer for (threads[0..started]) |thread| thread.join();
    for (&threads) |*thread| {
        thread.* = try std.Thread.spawn(.{}, Worker.run, .{&pool});
        started += 1;
    }
    for (threads) |thread| thread.join();
    started = 0;
    const usage = pool.metrics.routes.get(42).?;
    try std.testing.expectEqual(200, usage.count);
    try std.testing.expectEqual(3200, usage.total_bytes);
    try std.testing.expectEqual(16, usage.largest_bytes);
}

test "metrics disabled carries no bookkeeping" {
    if (metrics_enabled) return error.SkipZigTest;
    try std.testing.expectEqual(0, @sizeOf(@FieldType(PoolAllocator, "metrics")));
    try std.testing.expectEqual(0, @sizeOf(@FieldType(PoolAllocator.Block, "owner")));
    var pool = PoolAllocator.init(std.testing.io, std.testing.allocator);
    defer pool.deinit();
    const lease = try pool.suballocator();
    try pool.identify(lease, .{ .id = 1 });
    _ = try lease.alloc(u8, 8);
    try pool.reset(lease);
}

test "teardown reports outstanding leases once and frees all bookkeeping" {
    var pool = PoolAllocator.init(std.testing.io, std.testing.allocator);
    const returned = try pool.suballocator();
    try pool.identify(returned, comptime PoolAllocator.Operation.route("test", "test", "shutdown", "returned"));
    _ = try returned.alloc(u8, 13);
    try pool.reset(returned);
    const outstanding = try pool.suballocator();
    try pool.identify(outstanding, comptime PoolAllocator.Operation.route("test", "test", "shutdown", "outstanding"));
    _ = try outstanding.alloc(u8, 37);
    // Also verifies teardown frees active blocks and the metrics map through testing.allocator.
    pool.deinit();
}
