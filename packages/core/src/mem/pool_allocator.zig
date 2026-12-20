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
        /// Full allocation tag. Null uses an ID-based tag for runtime operations.
        tag: ?[]const u8 = null,

        pub fn allocationTag(self: Operation, buf: *[32]u8) []const u8 {
            return self.tag orelse (std.fmt.bufPrint(buf, "kwatcher:runtime:{x}", .{self.id}) catch unreachable);
        }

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
        operation_id: ?u32 = null,
        total_bytes: u64 = 0,
        largest_bytes: usize = 0,
        count: u64 = 0,
    };

    const TagContext = struct {
        pub fn hash(_: TagContext, tag: ?[]const u8) u64 {
            return if (tag) |key| std.hash.Wyhash.hash(0, key) else 0;
        }

        pub fn eql(_: TagContext, a: ?[]const u8, b: ?[]const u8) bool {
            if (a) |key| return if (b) |other| std.mem.eql(u8, key, other) else false;
            return b == null;
        }
    };

    const Metrics = struct {
        // A trace hash is not a unique identifier for an allocation tag.
        routes: std.HashMapUnmanaged(?[]const u8, Usage, TagContext, 80) = .{},
        dropped_samples: u64 = 0,
    };

    pub const MetricsRow = struct { tag: ?[]const u8, usage: Usage };
    pub const MetricsSnapshot = struct {
        free_blocks: usize,
        leased_blocks: usize,
        dropped_samples: u64 = 0,
        rows: []MetricsRow = &.{},

        pub fn deinit(self: *MetricsSnapshot, scratch: std.mem.Allocator) void {
            scratch.free(self.rows);
            self.rows = &.{};
        }
    };

    metrics: if (metrics_enabled) Metrics else void = if (metrics_enabled) .{} else {},
    /// Serializes `metrics` and block ownership. Never taken when metrics
    /// are compiled out.
    metrics_mutex: std.Io.Mutex = .init,
    io: std.Io,
    underlying: std.mem.Allocator,

    /// Free blocks as a lock-free stack: `Head.index` is a block index + 1
    /// (0 = empty) and `Head.tag` changes on every update, so a pop can't
    /// succeed against a head that was popped and pushed back in between (ABA).
    free_head: std.atomic.Value(u64) = .init(0),
    free_count: std.atomic.Value(usize) = .init(0),
    leased_count: std.atomic.Value(usize) = .init(0),

    /// Every block ever created, in append-only segments (segment `k` holds
    /// `first_segment_len << k` blocks). Blocks never move, so an index maps
    /// to its block without a lock.
    segments: [segment_count]std.atomic.Value(?[*]Block) = @splat(.init(null)),
    block_count: std.atomic.Value(u32) = .init(0),
    /// Serializes creating blocks, which calls `underlying` (not necessarily
    /// thread-safe). Leasing and returning existing blocks never take it.
    grow_mutex: std.Io.Mutex = .init,

    const first_segment_len = 64;
    const first_segment_shift = std.math.log2_int(u64, first_segment_len);
    const segment_count = 32 - first_segment_shift;

    const Head = packed struct(u64) {
        index: u32,
        tag: u32,
    };

    pub fn init(io: std.Io, allocator: std.mem.Allocator) PoolAllocator {
        return .{
            .io = io,
            .underlying = allocator,
        };
    }

    pub fn suballocator(self: *PoolAllocator) !std.mem.Allocator {
        return self.lease(2 * std.heap.page_size_max);
    }

    /// FIXME: This doesn't currently work because we create a block of a weird size and then the regular creation will lease that block out instead of the normal one.
    /// This needs whole lot more piping.
    pub fn suballocatorCustom(self: *PoolAllocator, size: usize) !std.mem.Allocator {
        return self.lease(size);
    }

    fn lease(self: *PoolAllocator, size: usize) !std.mem.Allocator {
        const block = self.pop() orelse try self.create(size);
        block.leased.store(true, .release);
        _ = self.leased_count.fetchAdd(1, .monotonic);
        return block.allocator();
    }

    /// Blocks currently leased out.
    pub fn leasedCount(self: *const PoolAllocator) usize {
        return self.leased_count.load(.monotonic);
    }

    /// Blocks waiting in the pool to be leased.
    pub fn freeCount(self: *const PoolAllocator) usize {
        return self.free_count.load(.monotonic);
    }

    /// Copy completed intervals only, without modifying leases or counters.
    /// Rows are owned by scratch; tag and operation strings borrow from the pool.
    pub fn snapshotMetrics(self: *PoolAllocator, scratch: std.mem.Allocator) !MetricsSnapshot {
        var result: MetricsSnapshot = .{ .free_blocks = self.freeCount(), .leased_blocks = self.leasedCount() };
        if (!metrics_enabled) return result;
        self.metrics_mutex.lockUncancelable(self.io);
        var count = self.metrics.routes.count();
        self.metrics_mutex.unlock(self.io);
        while (true) {
            const rows = try scratch.alloc(MetricsRow, count);
            self.metrics_mutex.lockUncancelable(self.io);
            count = self.metrics.routes.count();
            if (count != rows.len) {
                self.metrics_mutex.unlock(self.io);
                scratch.free(rows);
                continue;
            }
            defer self.metrics_mutex.unlock(self.io);
            var entries = self.metrics.routes.iterator();
            for (rows) |*row| {
                const entry = entries.next().?;
                row.* = .{ .tag = entry.key_ptr.*, .usage = entry.value_ptr.* };
            }
            result.rows = rows;
            result.dropped_samples = self.metrics.dropped_samples;
            return result;
        }
    }

    /// The block behind `alloc` if it is a live lease of this pool. Foreign
    /// allocators are rejected by their vtable without dereferencing them.
    fn leasedBlock(self: *PoolAllocator, alloc: std.mem.Allocator) ?*Block {
        if (alloc.vtable != &Block.vtable) return null;
        const block: *Block = @ptrCast(@alignCast(alloc.ptr));
        if (block.pool != self or !block.leased.load(.acquire)) return null;
        return block;
    }

    fn blockAt(self: *PoolAllocator, index: u32) *Block {
        const slot = @as(u64, index) + first_segment_len;
        const seg = std.math.log2_int(u64, slot) - first_segment_shift;
        const offset = slot - (@as(u64, first_segment_len) << seg);
        return &self.segments[seg].load(.acquire).?[offset];
    }

    fn pop(self: *PoolAllocator) ?*Block {
        var head: Head = @bitCast(self.free_head.load(.acquire));
        while (head.index != 0) {
            const block = self.blockAt(head.index - 1);
            const next: Head = .{ .index = block.next.load(.monotonic), .tag = head.tag +% 1 };
            head = @bitCast(self.free_head.cmpxchgWeak(@bitCast(head), @bitCast(next), .acq_rel, .acquire) orelse {
                _ = self.free_count.fetchSub(1, .monotonic);
                return block;
            });
        }
        return null;
    }

    fn push(self: *PoolAllocator, block: *Block) void {
        var head: Head = @bitCast(self.free_head.load(.monotonic));
        while (true) {
            block.next.store(head.index, .monotonic);
            const next: Head = .{ .index = block.index + 1, .tag = head.tag +% 1 };
            head = @bitCast(self.free_head.cmpxchgWeak(@bitCast(head), @bitCast(next), .release, .monotonic) orelse break);
        }
        _ = self.free_count.fetchAdd(1, .monotonic);
    }

    fn create(self: *PoolAllocator, size: usize) !*Block {
        self.grow_mutex.lockUncancelable(self.io);
        defer self.grow_mutex.unlock(self.io);

        const index = self.block_count.load(.monotonic);
        if (index == std.math.maxInt(u32)) return error.OutOfMemory;
        const slot = @as(u64, index) + first_segment_len;
        const seg = std.math.log2_int(u64, slot) - first_segment_shift;
        const offset = slot - (@as(u64, first_segment_len) << seg);

        const blocks = self.segments[seg].load(.monotonic) orelse blk: {
            const fresh = try self.underlying.alloc(Block, @as(usize, first_segment_len) << seg);
            self.segments[seg].store(fresh.ptr, .release);
            break :blk fresh.ptr;
        };
        const page = try self.underlying.alloc(u8, size);
        const block = &blocks[offset];
        block.* = .{ .pool = self, .index = index, .page = page };
        self.block_count.store(index + 1, .release);
        return block;
    }

    /// First owner wins until reset returns this lease to the pool.
    /// Foreign/non-live allocators are rejected without dereferencing their context.
    pub fn identify(self: *PoolAllocator, alloc: std.mem.Allocator, operation: Operation) !void {
        if (!metrics_enabled) return;
        const block = self.leasedBlock(alloc) orelse return error.InvalidAllocator;
        self.metrics_mutex.lockUncancelable(self.io);
        defer self.metrics_mutex.unlock(self.io);
        if (block.owner == null) block.owner = operation;
    }

    /// Called with `metrics_mutex` held, before a counter is cleared or destroyed.
    fn sample(self: *PoolAllocator, block: *Block) void {
        if (!metrics_enabled) return;
        const usage = self.usageFor(block.owner) catch {
            self.metrics.dropped_samples += 1;
            return;
        };
        usage.total_bytes += block.len;
        usage.largest_bytes = @max(usage.largest_bytes, block.len);
        usage.count += 1;
    }

    fn usageFor(self: *PoolAllocator, owner: ?Operation) !*Usage {
        var buf: [32]u8 = undefined;
        const tag = if (owner) |op| op.allocationTag(&buf) else null;
        if (self.metrics.routes.getPtr(tag)) |value| return value;
        const key = if (tag) |name| try self.underlying.dupe(u8, name) else null;
        errdefer if (key) |name| self.underlying.free(name);
        const entry = try self.metrics.routes.getOrPut(self.underlying, key);
        entry.value_ptr.* = .{
            .name = if (owner) |op| op.name else "unattributed",
            .operation_id = if (owner) |op| op.id else null,
        };
        return entry.value_ptr;
    }

    fn report(self: *PoolAllocator) void {
        if (!metrics_enabled) return;
        std.debug.print("Pool memory metrics ({x}): total_bytes largest_bytes count\n", .{@intFromPtr(self)});
        var entries = self.metrics.routes.iterator();
        while (entries.next()) |entry| {
            const usage = entry.value_ptr;
            if (usage.operation_id) |id| {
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
        const block = self.leasedBlock(alloc) orelse return error.InvalidAllocator;
        if (metrics_enabled) {
            self.metrics_mutex.lockUncancelable(self.io);
            defer self.metrics_mutex.unlock(self.io);
            self.sample(block);
        }
        block.len = 0;
        return alloc;
    }

    pub fn reset(self: *PoolAllocator, alloc: std.mem.Allocator) !void {
        if (alloc.vtable != &Block.vtable) return error.InvalidAllocator;
        const block: *Block = @ptrCast(@alignCast(alloc.ptr));
        if (block.pool != self) return error.InvalidAllocator;
        // Exactly one reset of a lease wins; a repeated or stale one fails.
        if (block.leased.cmpxchgStrong(true, false, .acq_rel, .monotonic) != null)
            return error.InvalidAllocator;

        if (metrics_enabled) {
            self.metrics_mutex.lockUncancelable(self.io);
            defer self.metrics_mutex.unlock(self.io);
            self.sample(block);
            block.owner = null;
        }
        block.len = 0;
        _ = self.leased_count.fetchSub(1, .monotonic);
        self.push(block);
    }

    pub fn deinit(self: *PoolAllocator) void {
        // WARNING: This does not wait for users to be done with their allocator before freeing
        // This can and will segfault in multithreaded scenarios at shutdown.
        self.grow_mutex.lockUncancelable(self.io);
        defer self.grow_mutex.unlock(self.io);

        const count = self.block_count.load(.acquire);
        if (metrics_enabled) {
            for (0..count) |i| {
                const block = self.blockAt(@intCast(i));
                if (block.leased.load(.acquire)) self.sample(block);
            }
            self.report();
            var keys = self.metrics.routes.keyIterator();
            while (keys.next()) |key| if (key.*) |tag| self.underlying.free(tag);
            self.metrics.routes.deinit(self.underlying);
        }

        for (0..count) |i| self.underlying.free(self.blockAt(@intCast(i)).page);
        for (&self.segments, 0..) |*seg, k| {
            if (seg.load(.acquire)) |blocks| self.underlying.free(blocks[0 .. @as(usize, first_segment_len) << @intCast(k)]);
        }
    }

    const Block = struct {
        owner: if (metrics_enabled) ?Operation else void = if (metrics_enabled) null else {},
        pool: *PoolAllocator,
        /// Position in the pool's segments; the free list links by index.
        index: u32,
        /// Next free block's index + 1 (0 = none). Only meaningful while free.
        next: std.atomic.Value(u32) = .init(0),
        leased: std.atomic.Value(bool) = .init(false),
        page: []u8,
        len: usize = 0,

        const vtable: std.mem.Allocator.VTable = .{
            .alloc = Block.alloc,
            .resize = Block.resize,
            .remap = Block.remap,
            .free = Block.free,
        };

        pub fn allocator(self: *Block) std.mem.Allocator {
            return .{
                .ptr = @ptrCast(@alignCast(self)),
                .vtable = &vtable,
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
    try std.testing.expectEqual(1, pool.leasedCount());
    try std.testing.expectEqual(0, pool.freeCount());

    const block: *PoolAllocator.Block = @ptrCast(@alignCast(recycled.ptr));
    try std.testing.expectEqual(0, block.len);

    // The lease is still valid and still ours: returning it hands the block back.
    try pool.reset(recycled);
    try std.testing.expectEqual(0, pool.leasedCount());
    try std.testing.expectEqual(1, pool.freeCount());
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
    const usage = pool.metrics.routes.get(a.tag).?;
    try std.testing.expectEqual(30, usage.total_bytes);
    try std.testing.expectEqual(30, usage.largest_bytes);
    try std.testing.expectEqual(2, usage.count);
    try std.testing.expect(pool.metrics.routes.get(b.tag) == null);
    try std.testing.expectError(error.InvalidAllocator, pool.reset(lease));
    try std.testing.expectError(error.InvalidAllocator, pool.identify(lease, b));
    lease = try pool.suballocator();
    try pool.identify(lease, b);
    _ = try lease.alloc(u8, 11);
    try pool.reset(lease);
    try std.testing.expectEqual(11, pool.metrics.routes.get(b.tag).?.total_bytes);
    lease = try pool.suballocator();
    try pool.reset(lease);
    try std.testing.expectEqual(1, pool.metrics.routes.get(null).?.count);
    try std.testing.expectEqual(0, pool.metrics.routes.get(null).?.total_bytes);
}

test "live pool capture keeps full tags despite operation hash collisions" {
    if (!metrics_enabled) return error.SkipZigTest;
    var pool = PoolAllocator.init(std.testing.io, std.testing.allocator);
    defer pool.deinit();
    const first = try pool.suballocator();
    try pool.identify(first, .{ .id = 10, .tag = "http:public:first" });
    _ = try first.alloc(u8, 7);
    try pool.reset(first);
    const second = try pool.suballocator();
    try pool.identify(second, .{ .id = 10, .tag = "http:public:second" });
    _ = try second.alloc(u8, 11);
    _ = try pool.recycle(second);
    _ = try second.alloc(u8, 19); // The active interval is not collected.
    defer pool.reset(second) catch unreachable;
    try pool.reset(try pool.suballocator());

    var snap = try pool.snapshotMetrics(std.testing.allocator);
    defer snap.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), snap.leased_blocks);
    try std.testing.expectEqual(@as(usize, 1), snap.free_blocks);
    try std.testing.expectEqual(@as(usize, 3), snap.rows.len);
    for (snap.rows) |row| {
        const expected: u64 = if (row.tag) |tag|
            if (std.mem.eql(u8, tag, "http:public:first")) 7 else if (std.mem.eql(u8, tag, "http:public:second")) 11 else return error.UnexpectedTag
        else
            0;
        try std.testing.expectEqual(expected, row.usage.total_bytes);
        try std.testing.expectEqual(@as(u64, 1), row.usage.count);
    }
    var again = try pool.snapshotMetrics(std.testing.allocator);
    defer again.deinit(std.testing.allocator);
    try std.testing.expectEqualDeep(snap, again);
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
    try std.testing.expectEqual(0, pool.leasedCount());
    try std.testing.expectEqual(1, pool.freeCount());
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
    const usage = pool.metrics.routes.get("kwatcher:runtime:2a").?;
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

test "concurrent leases are exclusive and all return to the pool" {
    var pool = PoolAllocator.init(std.testing.io, std.heap.page_allocator);
    defer pool.deinit();
    const Worker = struct {
        fn run(p: *PoolAllocator, id: u8) void {
            for (0..20_000) |_| {
                const lease = p.suballocator() catch @panic("lease failed");
                const bytes = lease.alloc(u8, 64) catch @panic("alloc failed");
                // A block leased to two threads at once would see the other's stamp.
                @memset(bytes, id);
                std.atomic.spinLoopHint();
                for (bytes) |b| if (b != id) @panic("block leased twice");
                p.reset(lease) catch @panic("reset failed");
            }
        }
    };
    var threads: [8]std.Thread = undefined;
    for (&threads, 0..) |*thread, i| thread.* = try std.Thread.spawn(.{}, Worker.run, .{ &pool, @as(u8, @intCast(i + 1)) });
    for (threads) |thread| thread.join();
    try std.testing.expectEqual(0, pool.leasedCount());
    // Blocks are only created when the free list is empty, so at most one per thread.
    try std.testing.expect(pool.freeCount() <= threads.len);
    try std.testing.expectEqual(pool.block_count.load(.monotonic), pool.freeCount());
}

test "blocks beyond the first segment map back to themselves" {
    var pool = PoolAllocator.init(std.testing.io, std.testing.allocator);
    defer pool.deinit();
    var leases: [200]std.mem.Allocator = undefined;
    for (&leases) |*l| l.* = try pool.suballocatorCustom(16);
    for (leases) |l| {
        const block: *PoolAllocator.Block = @ptrCast(@alignCast(l.ptr));
        try std.testing.expectEqual(block, pool.blockAt(block.index));
    }
    for (leases) |l| try pool.reset(l);
    try std.testing.expectEqual(200, pool.freeCount());
    try std.testing.expectError(error.InvalidAllocator, pool.reset(leases[0]));
}
