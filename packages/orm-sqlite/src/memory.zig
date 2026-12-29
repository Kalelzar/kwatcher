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

//! SQLite's memory.
//!
//! SQLite allocates and frees tens of kilobytes for every statement it
//! compiles. In a static Linux build its `malloc` is Zig's SmpAllocator, which
//! goes on to another CPU's free lists when one of its own is empty and leaves
//! behind what was freed there, so a busy process grows by about 10 KB per
//! handful of statements, to hundreds of megabytes, while SQLite uses two.
//! Here there is one set of free lists: what was freed is always found again.
//! SQLite's calls take a lock of its own around it anyway.
const std = @import("std");
const c = @import("zsqlite").c;

const Allocator = std.mem.Allocator;
const backing = std.heap.page_allocator;

/// In front of every block: the length of the whole block. Its size keeps
/// what follows aligned for anything.
const header = 16;
const min_shift = 5;
const max_shift = 16;
const class_count = max_shift - min_shift + 1;
/// What small blocks are cut from. Never given back.
const chunk = 256 * 1024;

const Pool = struct {
    mutex: std.atomic.Mutex = .unlocked,
    free: [class_count]?*Node = @splat(null),
    rest: []align(header) u8 = &.{},

    const Node = struct { next: ?*Node };

    fn classOf(len: usize) usize {
        return @max(std.math.log2_int_ceil(usize, len), min_shift) - min_shift;
    }

    fn lock(self: *Pool) void {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
    }

    /// `n` usable bytes.
    fn alloc(self: *Pool, n: usize) ?[*]u8 {
        const len = n + header;
        if (len > 1 << max_shift) {
            const whole = std.mem.alignForward(usize, len, std.heap.pageSize());
            const block = backing.alignedAlloc(u8, .fromByteUnits(header), whole) catch return null;
            return stamp(block.ptr, whole);
        }
        const class = classOf(len);
        const size = @as(usize, 1) << @intCast(class + min_shift);
        self.lock();
        defer self.mutex.unlock();
        if (self.free[class]) |node| {
            self.free[class] = node.next;
            return stamp(@ptrCast(@alignCast(node)), size);
        }
        if (self.rest.len < size) {
            self.keepRest();
            self.rest = backing.alignedAlloc(u8, .fromByteUnits(header), chunk) catch return null;
        }
        const block = self.rest[0..size];
        self.rest = @alignCast(self.rest[size..]);
        return stamp(block.ptr, size);
    }

    /// The end of a chunk goes to the free lists, biggest blocks first.
    fn keepRest(self: *Pool) void {
        while (self.rest.len >= 1 << min_shift) {
            const class = @min(std.math.log2_int(usize, self.rest.len), max_shift) - min_shift;
            const node: *Node = @ptrCast(self.rest.ptr);
            node.* = .{ .next = self.free[class] };
            self.free[class] = node;
            self.rest = @alignCast(self.rest[@as(usize, 1) << @intCast(class + min_shift) ..]);
        }
    }

    fn release(self: *Pool, p: [*]u8) void {
        const len = lengthOf(p);
        const start: [*]align(header) u8 = @alignCast(p - header);
        if (len > 1 << max_shift) return backing.free(start[0..len]);
        const class = classOf(len);
        const node: *Node = @ptrCast(start);
        self.lock();
        defer self.mutex.unlock();
        node.* = .{ .next = self.free[class] };
        self.free[class] = node;
    }

    fn resize(self: *Pool, p: [*]u8, n: usize) ?[*]u8 {
        const had = lengthOf(p) - header;
        // Room for it, and not far too much.
        if (n <= had and (n + header) * 4 > had) return p;
        const new = self.alloc(n) orelse return null;
        const both = @min(n, had);
        @memcpy(new[0..both], p[0..both]);
        self.release(p);
        return new;
    }

    fn stamp(start: [*]align(header) u8, len: usize) [*]u8 {
        @as(*usize, @ptrCast(start)).* = len;
        return start + header;
    }

    fn lengthOf(p: [*]u8) usize {
        return @as(*const usize, @ptrCast(@alignCast(p - header))).*;
    }
};

var pool: Pool = .{};

fn xMalloc(n: c_int) callconv(.c) ?*anyopaque {
    return if (n <= 0) null else pool.alloc(@intCast(n));
}

fn xFree(p: ?*anyopaque) callconv(.c) void {
    if (p) |block| pool.release(@ptrCast(block));
}

fn xRealloc(p: ?*anyopaque, n: c_int) callconv(.c) ?*anyopaque {
    const block = p orelse return xMalloc(n);
    if (n <= 0) {
        pool.release(@ptrCast(block));
        return null;
    }
    return pool.resize(@ptrCast(block), @intCast(n));
}

fn xSize(p: ?*anyopaque) callconv(.c) c_int {
    return if (p) |block| @intCast(Pool.lengthOf(@ptrCast(block)) - header) else 0;
}

fn xRoundup(n: c_int) callconv(.c) c_int {
    return (n +| 7) & ~@as(c_int, 7);
}

fn xInit(_: ?*anyopaque) callconv(.c) c_int {
    return c.SQLITE_OK;
}

fn xShutdown(_: ?*anyopaque) callconv(.c) void {}

const methods: c.sqlite3_mem_methods = .{
    .xMalloc = xMalloc,
    .xFree = xFree,
    .xRealloc = xRealloc,
    .xSize = xSize,
    .xRoundup = xRoundup,
    .xInit = xInit,
    .xShutdown = xShutdown,
    .pAppData = null,
};

var state: std.atomic.Value(enum(u8) { new, busy, done }) = .init(.new);

/// Before the first connection; SQLite can't change it later. If the program
/// has used SQLite by itself already, it stays as it is.
pub fn install() void {
    if (state.cmpxchgStrong(.new, .busy, .acquire, .acquire)) |other| {
        if (other == .busy) while (state.load(.acquire) == .busy) std.atomic.spinLoopHint();
        return;
    }
    _ = c.sqlite3_config(c.SQLITE_CONFIG_MALLOC, &methods);
    state.store(.done, .release);
}

const testing = std.testing;

test "what was freed is used again" {
    var p: Pool = .{};
    var held: [40]?[*]u8 = @splat(null);
    var rng = std.Random.DefaultPrng.init(1);
    const r = rng.random();
    // Every size many times over, but never more than 40 blocks at once.
    var chunks: usize = 0;
    var last: usize = 0;
    for (0..50_000) |i| {
        const slot = &held[r.uintLessThan(usize, held.len)];
        if (slot.*) |old| {
            for (old[0..8]) |b| try testing.expectEqual(old[0], b);
            p.release(old);
        }
        const n = r.intRangeAtMost(usize, 8, 40_000);
        slot.* = p.alloc(n).?;
        try testing.expect(std.mem.isAligned(@intFromPtr(slot.*.?), header));
        @memset(slot.*.?[0..n], @truncate(i));
        const at = @intFromPtr(p.rest.ptr) + p.rest.len;
        if (at != last) chunks += 1;
        last = at;
    }
    // 40 blocks of 64 KB are 10 chunks; the classes don't share them.
    try testing.expect(chunks < 40);
}

test "blocks grow and shrink with their content" {
    var p: Pool = .{};
    var block = p.alloc(10).?;
    @memcpy(block[0..10], "0123456789");
    for ([_]usize{ 100, 5_000, 70_000, 3_000_000, 60_000, 10 }) |n| {
        block = p.resize(block, n).?;
        try testing.expect(Pool.lengthOf(block) >= n + header);
        try testing.expectEqualStrings("0123456789", block[0..10]);
    }
    p.release(block);
}

test "SQLite uses it" {
    var db = try @import("db.zig").Db.open(":memory:");
    defer db.close();
    pool.lock();
    const used = pool.rest.len != 0;
    pool.mutex.unlock();
    try testing.expect(used);
    try db.exec("CREATE TABLE t(x TEXT)");
    try db.exec("INSERT INTO t WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 2000) SELECT printf('%0*d', i, i) FROM n");
    try testing.expectEqual(2_001_000, try db.scalarInt("SELECT sum(length(x)) FROM t"));
}
