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

//! Request memory for parked requests: fixed-size blocks leased from a
//! `PoolAllocator` whose only backing is one reserved region. The region is
//! mapped once with MAP_NORESERVE, so pages are committed on first touch and
//! never unmapped; blocks go back to the pool, not the kernel. A full region
//! is backpressure: `lease` waits for blocks to come back, like a full queue.

const std = @import("std");
const builtin = @import("builtin");
const core = @import("kw-core");
const httpz = @import("httpz");

pub const RequestBlocks = struct {
    io: std.Io,
    region: []align(std.heap.page_size_min) u8,
    fba: std.heap.FixedBufferAllocator,
    pool: core.mem.PoolAllocator,
    block_size: usize,
    /// How long `lease` waits for a block when the region is used up.
    wait: std.Io.Duration,

    /// Poll interval while waiting for a block to come back.
    const retry: std.Io.Duration = .fromMicroseconds(50);

    /// In place: the pool keeps a pointer to `fba`.
    pub fn init(self: *RequestBlocks, io: std.Io, bytes: usize, block_size: usize, wait: std.Io.Duration) !void {
        const region = if (builtin.os.tag == .windows)
            try std.heap.page_allocator.alignedAlloc(u8, .fromByteUnits(std.heap.page_size_min), bytes)
        else
            try std.posix.mmap(
                null,
                bytes,
                .{ .READ = true, .WRITE = true },
                .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .NORESERVE = true },
                -1,
                0,
            );
        self.* = .{
            .io = io,
            .region = region,
            .fba = .init(region),
            .pool = undefined,
            .block_size = block_size,
            .wait = wait,
        };
        self.pool = .init(io, self.fba.allocator());
    }

    /// Only once nothing holds a block (the server is gone).
    pub fn deinit(self: *RequestBlocks) void {
        self.pool.deinit();
        if (builtin.os.tag == .windows) {
            std.heap.page_allocator.free(self.region);
        } else {
            std.posix.munmap(self.region);
        }
    }

    pub fn source(self: *RequestBlocks) httpz.BlockSource {
        return .{
            .ptr = self,
            .vtable = &.{ .lease = lease, .release = release },
            .block_size = self.block_size,
        };
    }

    fn tryLease(self: *RequestBlocks) ?httpz.BlockSource.Lease {
        // One block size per pool, so `suballocatorCustom` never mixes sizes.
        const handle = self.pool.suballocatorCustom(self.block_size) catch return null;
        const bytes = handle.alloc(u8, self.block_size) catch {
            self.pool.reset(handle) catch {};
            return null;
        };
        return .{ .bytes = bytes, .handle = handle };
    }

    fn lease(ptr: *anyopaque) ?httpz.BlockSource.Lease {
        const self: *RequestBlocks = @ptrCast(@alignCast(ptr));
        if (self.tryLease()) |l| return l;
        // The region is used up: wait for in-flight requests to hand blocks
        // back. This stalls the calling I/O thread, which stops it reading.
        const deadline = std.Io.Timestamp.now(self.io, .awake).addDuration(self.wait);
        while (std.Io.Timestamp.now(self.io, .awake).compare(.lt, deadline)) {
            self.io.sleep(retry, .awake) catch return null;
            if (self.tryLease()) |l| return l;
        }
        return null;
    }

    fn release(ptr: *anyopaque, handle: std.mem.Allocator) void {
        const self: *RequestBlocks = @ptrCast(@alignCast(ptr));
        self.pool.reset(handle) catch {};
    }
};

test "blocks come from the region and are reused" {
    var blocks: RequestBlocks = undefined;
    try blocks.init(std.testing.io, 1 << 20, 8192, .fromMilliseconds(0));
    defer blocks.deinit();
    const src = blocks.source();

    const a = src.vtable.lease(src.ptr).?;
    const region_start = @intFromPtr(blocks.region.ptr);
    try std.testing.expect(@intFromPtr(a.bytes.ptr) >= region_start);
    try std.testing.expect(@intFromPtr(a.bytes.ptr) + a.bytes.len <= region_start + blocks.region.len);
    try std.testing.expectEqual(8192, a.bytes.len);
    src.vtable.release(src.ptr, a.handle);

    const b = src.vtable.lease(src.ptr).?;
    try std.testing.expectEqual(a.bytes.ptr, b.bytes.ptr);
    src.vtable.release(src.ptr, b.handle);
}

test "a used-up region fails leases after the wait" {
    var blocks: RequestBlocks = undefined;
    // Room for a handful of blocks plus the pool's bookkeeping.
    try blocks.init(std.testing.io, 64 * 1024, 8192, .fromMilliseconds(5));
    defer blocks.deinit();
    const src = blocks.source();

    var held: [16]httpz.BlockSource.Lease = undefined;
    var n: usize = 0;
    while (n < held.len) : (n += 1) held[n] = src.vtable.lease(src.ptr) orelse break;
    try std.testing.expect(n > 0 and n < held.len);
    try std.testing.expect(src.vtable.lease(src.ptr) == null);

    // Handing one back makes room again.
    src.vtable.release(src.ptr, held[n - 1].handle);
    const again = src.vtable.lease(src.ptr).?;
    held[n - 1] = again;
    for (held[0..n]) |l| src.vtable.release(src.ptr, l.handle);
}

test "a chain over the region spans blocks and returns them" {
    var blocks: RequestBlocks = undefined;
    try blocks.init(std.testing.io, 1 << 20, 4096, .fromMilliseconds(0));
    defer blocks.deinit();
    var chain = httpz.BlockChain.init(blocks.source(), std.testing.allocator);
    const a = chain.allocator();
    for (0..20) |_| _ = try a.alloc(u8, 1000);
    try std.testing.expect(blocks.pool.leasedCount() >= 5);
    chain.reset();
    try std.testing.expectEqual(0, blocks.pool.leasedCount());
}
