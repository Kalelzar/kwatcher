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
const metac = @import("../utils/meta_compat.zig");
const enabled = @import("build_config").enable_metrics;

/// Tagged proxies to a caller-owned backing allocator. Keep this owner at a
/// stable address after first use, and deinit it only after every proxy user
/// has finished. Bookkeeping is excluded from tag totals. Cross-tag frees are
/// forwarded normally; matching allocation/free tags is the caller's duty.
pub const PersistentAllocator = struct {
    io: std.Io,
    backing: std.mem.Allocator,
    state: if (enabled) State else void = if (enabled) .{} else {},

    const State = struct {
        entries: std.StringHashMapUnmanaged(*Entry) = .{},
        mutex: std.Io.Mutex = .init,
    };

    pub const Stats = struct {
        allocated_bytes: u64 = 0,
        freed_bytes: u64 = 0,
        current_bytes: i64 = 0,
        peak_bytes: i64 = 0,
        allocations: u64 = 0,
        frees: u64 = 0,
    };

    pub const MetricsRow = struct { tag: []const u8, stats: Stats };

    /// Owned rows, with tags borrowed from this live owner. Use scratch
    /// memory outside the allocator being observed. Counters are not drained.
    pub fn snapshotMetrics(self: *PersistentAllocator, scratch: std.mem.Allocator) ![]MetricsRow {
        if (!enabled) return &.{};
        self.state.mutex.lockUncancelable(self.io);
        var count = self.state.entries.count();
        self.state.mutex.unlock(self.io);
        while (true) {
            const rows = try scratch.alloc(MetricsRow, count);
            self.state.mutex.lockUncancelable(self.io);
            count = self.state.entries.count();
            if (count != rows.len) {
                self.state.mutex.unlock(self.io);
                scratch.free(rows);
                continue;
            }
            defer self.state.mutex.unlock(self.io);
            var entries = self.state.entries.iterator();
            for (rows) |*row| {
                const entry = entries.next().?;
                row.* = .{ .tag = entry.key_ptr.*, .stats = entry.value_ptr.*.snapshot() };
            }
            return rows;
        }
    }

    const Entry = struct {
        backing: std.mem.Allocator,
        name: []const u8 = "",
        // Ordinary integer fields accessed atomically once the entry is published.
        stats: Stats = .{},

        fn allocator(self: *Entry) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &vtable };
        }

        const vtable: std.mem.Allocator.VTable = .{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        };

        fn grow(self: *Entry, bytes: usize) void {
            _ = @atomicRmw(u64, &self.stats.allocated_bytes, .Add, bytes, .monotonic);
            const amount: i64 = @intCast(bytes);
            const previous = @atomicRmw(i64, &self.stats.current_bytes, .Add, amount, .monotonic);
            self.peak(previous +% amount);
        }

        fn peak(self: *Entry, current: i64) void {
            _ = @atomicRmw(i64, &self.stats.peak_bytes, .Max, current, .monotonic);
        }

        fn shrink(self: *Entry, bytes: usize) void {
            _ = @atomicRmw(u64, &self.stats.freed_bytes, .Add, bytes, .monotonic);
            _ = @atomicRmw(i64, &self.stats.current_bytes, .Sub, @intCast(bytes), .monotonic);
        }

        fn resized(self: *Entry, before: usize, after: usize) void {
            if (after > before) self.grow(after - before) else self.shrink(before - after);
        }

        fn alloc(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
            const self: *Entry = @ptrCast(@alignCast(ptr));
            const result = self.backing.rawAlloc(len, alignment, ra) orelse return null;
            self.grow(len);
            _ = @atomicRmw(u64, &self.stats.allocations, .Add, 1, .monotonic);
            return result;
        }

        fn resize(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
            const self: *Entry = @ptrCast(@alignCast(ptr));
            if (!self.backing.rawResize(memory, alignment, new_len, ra)) return false;
            self.resized(memory.len, new_len);
            return true;
        }

        fn remap(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
            const self: *Entry = @ptrCast(@alignCast(ptr));
            const result = self.backing.rawRemap(memory, alignment, new_len, ra) orelse return null;
            self.resized(memory.len, new_len);
            return result;
        }

        fn free(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
            const self: *Entry = @ptrCast(@alignCast(ptr));
            self.backing.rawFree(memory, alignment, ra);
            self.shrink(memory.len);
            _ = @atomicRmw(u64, &self.stats.frees, .Add, 1, .monotonic);
        }

        fn snapshot(self: *const Entry) Stats {
            var result: Stats = undefined;
            inline for (metac.fields(Stats)) |field| {
                @field(result, field.name) = @atomicLoad(field.type, &@field(self.stats, field.name), .monotonic);
            }
            return result;
        }
    };

    pub fn init(io: std.Io, backing: std.mem.Allocator) PersistentAllocator {
        return .{ .io = io, .backing = backing };
    }

    /// Names are copied on first acquisition and may be runtime strings.
    pub fn suballocator(self: *PersistentAllocator, tag: []const u8) std.mem.Allocator.Error!TaggedAllocator {
        return self.acquire(null, tag);
    }

    /// Acquire a namespaced allocator for an API accepting std.mem.Allocator.
    pub fn allocatorFor(self: *PersistentAllocator, tag: []const u8) std.mem.Allocator.Error!std.mem.Allocator {
        return (try self.suballocator(tag)).allocator();
    }

    const Path = struct {
        parent: ?[]const u8,
        suffix: []const u8,
    };
    const PathContext = struct {
        pub fn hash(_: @This(), path: Path) u64 {
            var h = std.hash.Wyhash.init(0);
            if (path.parent) |parent| {
                h.update(parent);
                h.update(":");
            }
            h.update(path.suffix);
            return h.final();
        }
        pub fn eql(_: @This(), path: Path, stored: []const u8) bool {
            if (path.parent) |parent| {
                return stored.len > parent.len and
                    std.mem.eql(u8, stored[0..parent.len], parent) and
                    stored[parent.len] == ':' and
                    std.mem.eql(u8, stored[parent.len + 1 ..], path.suffix);
            }
            return std.mem.eql(u8, stored, path.suffix);
        }
    };

    fn acquire(self: *PersistentAllocator, parent: ?[]const u8, suffix: []const u8) std.mem.Allocator.Error!TaggedAllocator {
        if (!enabled) return .{ .inner = self.backing };
        self.state.mutex.lockUncancelable(self.io);
        defer self.state.mutex.unlock(self.io);
        const path: Path = .{ .parent = parent, .suffix = suffix };
        if (self.state.entries.getAdapted(path, PathContext{})) |entry| {
            return .{ .inner = entry.allocator(), .context = .{ .owner = self, .entry = entry } };
        }
        const name = if (parent) |prefix|
            try self.backing.print("{s}:{s}", .{ prefix, suffix })
        else
            try self.backing.dupe(u8, suffix);
        errdefer self.backing.free(name);
        const entry = try self.backing.create(Entry);
        errdefer self.backing.destroy(entry);
        entry.* = .{ .backing = self.backing, .name = name };
        try self.state.entries.put(self.backing, name, entry);
        return .{ .inner = entry.allocator(), .context = .{ .owner = self, .entry = entry } };
    }

    /// Report settled counters after all users have stopped. Never frees user
    /// allocations or deinits the backing allocator. Outstanding bytes are not
    /// a validated leak diagnosis, especially if tags were mixed on free.
    pub fn deinit(self: *PersistentAllocator) void {
        if (!enabled) return;
        std.debug.print("Persistent memory metrics: allocated_bytes freed_bytes current_bytes peak_bytes allocations frees\n", .{});
        var entries = self.state.entries.iterator();
        while (entries.next()) |entry| {
            const s = entry.value_ptr.*.snapshot();
            std.debug.print("  {s} {d} {d} {d} {d} {d} {d}\n", .{
                entry.key_ptr.*, s.allocated_bytes, s.freed_bytes, s.current_bytes,
                s.peak_bytes,    s.allocations,     s.frees,
            });
            self.backing.free(entry.key_ptr.*);
            self.backing.destroy(entry.value_ptr.*);
        }
        self.state.entries.deinit(self.backing);
    }
};

/// A copyable, non-owning handle. Children have independent counters and names
/// joined with ':'. Only the PersistentAllocator owner must outlive handles.
pub const TaggedAllocator = struct {
    inner: std.mem.Allocator,
    context: if (enabled) struct {
        owner: *PersistentAllocator,
        entry: *PersistentAllocator.Entry,
    } else void = if (enabled) undefined else {},

    pub const Error = std.mem.Allocator.Error;
    const Alignment = std.mem.Alignment;
    pub const noResize = std.mem.Allocator.noResize;
    pub const noRemap = std.mem.Allocator.noRemap;
    pub const noFree = std.mem.Allocator.noFree;

    pub fn allocator(self: TaggedAllocator) std.mem.Allocator {
        return self.inner;
    }

    pub fn suballocator(self: TaggedAllocator, suffix: []const u8) Error!TaggedAllocator {
        if (!enabled) return self;
        return self.context.owner.acquire(self.context.entry.name, suffix);
    }

    /// Acquire a child tag and expose its ordinary allocator handle.
    pub fn allocatorFor(self: TaggedAllocator, suffix: []const u8) Error!std.mem.Allocator {
        return (try self.suballocator(suffix)).allocator();
    }

    pub inline fn rawAlloc(a: TaggedAllocator, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
        return a.inner.rawAlloc(len, alignment, ret_addr);
    }

    pub inline fn rawResize(a: TaggedAllocator, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool {
        return a.inner.rawResize(memory, alignment, new_len, ret_addr);
    }

    pub inline fn rawRemap(a: TaggedAllocator, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        return a.inner.rawRemap(memory, alignment, new_len, ret_addr);
    }

    pub inline fn rawFree(a: TaggedAllocator, memory: []u8, alignment: Alignment, ret_addr: usize) void {
        return a.inner.rawFree(memory, alignment, ret_addr);
    }

    pub inline fn create(a: TaggedAllocator, comptime T: type) Error!*T {
        return a.inner.create(T);
    }

    pub inline fn destroy(self: TaggedAllocator, ptr: anytype) void {
        return self.inner.destroy(ptr);
    }

    pub inline fn alloc(self: TaggedAllocator, comptime T: type, n: usize) Error![]T {
        return self.inner.alloc(T, n);
    }

    pub inline fn allocWithOptions(
        self: TaggedAllocator,
        comptime Elem: type,
        n: usize,
        /// null means naturally aligned
        comptime optional_alignment: ?Alignment,
        comptime optional_sentinel: ?Elem,
    ) @TypeOf(self.inner.allocWithOptions(Elem, n, optional_alignment, optional_sentinel)) {
        return self.inner.allocWithOptions(Elem, n, optional_alignment, optional_sentinel);
    }

    pub inline fn allocWithOptionsRetAddr(
        self: TaggedAllocator,
        comptime Elem: type,
        n: usize,
        /// null means naturally aligned
        comptime optional_alignment: ?Alignment,
        comptime optional_sentinel: ?Elem,
        return_address: usize,
    ) @TypeOf(self.inner.allocWithOptions(Elem, n, optional_alignment, optional_sentinel)) {
        return self.inner.allocWithOptionsRetAddr(Elem, n, optional_alignment, optional_sentinel, return_address);
    }

    pub inline fn allocSentinel(
        self: TaggedAllocator,
        comptime Elem: type,
        n: usize,
        comptime sentinel: Elem,
    ) Error![:sentinel]Elem {
        return self.inner.allocSentinel(Elem, n, sentinel);
    }

    pub inline fn alignedAlloc(
        self: TaggedAllocator,
        comptime T: type,
        /// null means naturally aligned
        comptime alignment: ?Alignment,
        n: usize,
    ) Error![]align(if (alignment) |a| a.toByteUnits() else @alignOf(T)) T {
        return self.inner.alignedAlloc(T, alignment, n);
    }

    pub inline fn allocAdvancedWithRetAddr(
        self: TaggedAllocator,
        comptime T: type,
        /// null means naturally aligned
        comptime alignment: ?Alignment,
        n: usize,
        return_address: usize,
    ) Error![]align(if (alignment) |a| a.toByteUnits() else @alignOf(T)) T {
        return self.inner.allocAdvancedWithRetAddr(T, alignment, n, return_address);
    }

    pub inline fn resize(self: TaggedAllocator, allocation: anytype, new_len: usize) bool {
        return self.inner.resize(allocation, new_len);
    }

    pub inline fn remap(self: TaggedAllocator, allocation: anytype, new_len: usize) t: {
        const Slice = @typeInfo(@TypeOf(allocation)).pointer;
        break :t ?[]align(Slice.attrs.@"align" orelse @alignOf(Slice.child)) Slice.child;
    } {
        return self.inner.remap(allocation, new_len);
    }

    pub inline fn realloc(self: TaggedAllocator, old_mem: anytype, new_n: usize) t: {
        const Slice = @typeInfo(@TypeOf(old_mem)).pointer;
        break :t Error![]align(Slice.attrs.@"align" orelse @alignOf(Slice.child)) Slice.child;
    } {
        return self.inner.realloc(old_mem, new_n);
    }

    pub inline fn reallocAdvanced(
        self: TaggedAllocator,
        old_mem: anytype,
        new_n: usize,
        return_address: usize,
    ) t: {
        const Slice = @typeInfo(@TypeOf(old_mem)).pointer;
        break :t Error![]align(Slice.attrs.@"align" orelse @alignOf(Slice.child)) Slice.child;
    } {
        return self.inner.reallocAdvanced(old_mem, new_n, return_address);
    }

    pub inline fn free(self: TaggedAllocator, memory: anytype) void {
        return self.inner.free(memory);
    }

    pub inline fn dupe(self: TaggedAllocator, comptime T: type, m: []const T) Error![]T {
        return self.inner.dupe(T, m);
    }

    pub inline fn dupeSentinel(self: TaggedAllocator, comptime T: type, m: []const T, comptime sentinel: T) Error![:sentinel]T {
        return self.inner.dupeSentinel(T, m, sentinel);
    }
};

test "tags are stable across registry growth and independent between owners" {
    if (!enabled) return error.SkipZigTest;
    var owner = PersistentAllocator.init(std.testing.io, std.testing.allocator);
    defer owner.deinit();
    var other = PersistentAllocator.init(std.testing.io, std.testing.allocator);
    defer other.deinit();
    const a = try owner.suballocator("a");
    const memory = try a.alloc(u8, 37);
    inline for (0..32) |i| _ = try owner.suballocator(std.fmt.comptimePrint("tag:{d}", .{i}));
    const same = try owner.suballocator("a" ++ "");
    try std.testing.expectEqual(a.allocator().ptr, same.allocator().ptr);
    try std.testing.expect((try other.suballocator("a")).allocator().ptr != a.allocator().ptr);
    same.free(memory);
    const stats = owner.state.entries.get("a").?.snapshot();
    try std.testing.expectEqual(37, stats.allocated_bytes);
    try std.testing.expectEqual(37, stats.freed_bytes);
    try std.testing.expectEqual(0, stats.current_bytes);
    try std.testing.expectEqual(37, stats.peak_bytes);
    try std.testing.expectEqual(1, stats.allocations);
    try std.testing.expectEqual(1, stats.frees);
}

fn acquisitionFailure(backing: std.mem.Allocator) !void {
    var owner = PersistentAllocator.init(std.testing.io, backing);
    defer owner.deinit();
    const allocator = try owner.suballocator("test");
    const buffer = try allocator.alloc(u8, 16);
    allocator.free(buffer);
    _ = try owner.suballocator("test");
}

test "live metrics capture every full tag without draining or merging owners" {
    var left = PersistentAllocator.init(std.testing.io, std.testing.allocator);
    defer left.deinit();
    var right = PersistentAllocator.init(std.testing.io, std.testing.allocator);
    defer right.deinit();
    var runtime_tag = [_]u8{ 'a', ':', 'b' };
    const a = try left.allocatorFor(&runtime_tag);
    runtime_tag[0] = 'x';
    _ = try left.allocatorFor("");
    const b = try right.allocatorFor("a:b");
    const buf_a = try a.alloc(u8, 7);
    defer a.free(buf_a);
    const buf_b = try b.alloc(u8, 11);
    defer b.free(buf_b);
    const rows = try left.snapshotMetrics(std.testing.allocator);
    defer std.testing.allocator.free(rows);
    const other = try right.snapshotMetrics(std.testing.allocator);
    defer std.testing.allocator.free(other);
    if (!enabled) {
        try std.testing.expectEqual(@as(usize, 0), rows.len);
        return;
    }
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    for (rows) |row| {
        if (row.tag.len == 0) {
            try std.testing.expectEqual(@as(u64, 0), row.stats.allocations);
        } else {
            try std.testing.expectEqualStrings("a:b", row.tag);
            try std.testing.expectEqual(@as(i64, 7), row.stats.current_bytes);
        }
    }
    try std.testing.expectEqualStrings("a:b", other[0].tag);
    try std.testing.expectEqual(@as(i64, 11), other[0].stats.current_bytes);
    const again = try left.snapshotMetrics(std.testing.allocator);
    defer std.testing.allocator.free(again);
    try std.testing.expectEqualDeep(rows, again);
}

test "bookkeeping OOM is failure atomic and existing tags need no allocation" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, acquisitionFailure, .{});
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var owner = PersistentAllocator.init(std.testing.io, failing.allocator());
    defer owner.deinit();
    const a = try owner.suballocator("existing");
    failing.fail_index = failing.alloc_index;
    const again = try owner.suballocator("existing");
    if (enabled) try std.testing.expectEqual(a.allocator().ptr, again.allocator().ptr);
    try std.testing.expectError(error.OutOfMemory, a.alloc(u8, 8));
    if (enabled) {
        try std.testing.expectError(error.OutOfMemory, owner.suballocator("new"));
        try std.testing.expectEqual(1, owner.state.entries.count());
        try std.testing.expectEqual(0, owner.state.entries.get("existing").?.snapshot().allocated_bytes);
    }
}

// Deterministic backing behavior exercises both raw remapping and Allocator's
// allocate/copy/free fallback, independent of platform allocator heuristics.
const TestBacking = struct {
    can_resize: bool = false,
    can_remap: bool = false,
    last_alignment: std.mem.Alignment = .@"1",
    last_ra: usize = 0,

    fn allocator(self: *@This()) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn observe(self: *@This(), alignment: std.mem.Alignment, ra: usize) void {
        self.last_alignment = alignment;
        self.last_ra = ra;
    }
    fn alloc(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(ptr));
        self.observe(alignment, ra);
        return std.heap.page_allocator.rawAlloc(len, alignment, ra);
    }
    fn resize(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) bool {
        const self: *@This() = @ptrCast(@alignCast(ptr));
        self.observe(alignment, ra);
        // page_allocator: the 0.17 testing SafeAllocator never resizes in place.
        return self.can_resize and std.heap.page_allocator.rawResize(memory, alignment, len, ra);
    }
    fn remap(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(ptr));
        self.observe(alignment, ra);
        if (!self.can_remap) return null;
        const next = std.heap.page_allocator.rawAlloc(len, alignment, ra) orelse return null;
        @memcpy(next[0..@min(len, memory.len)], memory[0..@min(len, memory.len)]);
        std.heap.page_allocator.rawFree(memory, alignment, ra);
        return next;
    }
    fn free(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *@This() = @ptrCast(@alignCast(ptr));
        self.observe(alignment, ra);
        std.heap.page_allocator.rawFree(memory, alignment, ra);
    }
};

test "forwarding preserves alignment and return addresses and counts only successful size changes" {
    var backing: TestBacking = .{};
    var owner = PersistentAllocator.init(std.testing.io, backing.allocator());
    defer owner.deinit();
    const a = try owner.suballocator("resize");
    var memory: []u8 = (a.rawAlloc(64, .@"64", 123) orelse return error.OutOfMemory)[0..64];
    var live = true;
    errdefer if (live) a.rawFree(memory, .@"64", 0);
    @memset(memory, 0x5a);
    try std.testing.expectEqual(std.mem.Alignment.@"64", backing.last_alignment);
    try std.testing.expectEqual(123, backing.last_ra);
    try std.testing.expectEqual(0, @intFromPtr(memory.ptr) % 64);
    try std.testing.expect(!a.rawResize(memory, .@"64", 96, 124));
    try std.testing.expect(a.rawRemap(memory, .@"64", 96, 125) == null);
    if (enabled) try std.testing.expectEqual(64, owner.state.entries.get("resize").?.snapshot().allocated_bytes);
    backing.can_remap = true;
    memory = (a.rawRemap(memory, .@"64", 128, 126) orelse return error.OutOfMemory)[0..128];
    try std.testing.expectEqual(126, backing.last_ra);
    for (memory[0..64]) |byte| try std.testing.expectEqual(0x5a, byte);
    backing.can_resize = true;
    try std.testing.expect(a.rawResize(memory, .@"64", 96, 127));
    memory = memory[0..96];
    try std.testing.expect(a.rawResize(memory, .@"64", 112, 127));
    memory = memory.ptr[0..112];
    a.rawFree(memory, .@"64", 128);
    live = false;
    try std.testing.expectEqual(128, backing.last_ra);
    if (enabled) {
        const s = owner.state.entries.get("resize").?.snapshot();
        try std.testing.expectEqual(144, s.allocated_bytes);
        try std.testing.expectEqual(144, s.freed_bytes);
        try std.testing.expectEqual(0, s.current_bytes);
        try std.testing.expectEqual(128, s.peak_bytes);
        try std.testing.expectEqual(1, s.allocations);
        try std.testing.expectEqual(1, s.frees);
    }
}

test "realloc fallback and caller-owned arena retain their tag" {
    var backing: TestBacking = .{};
    var owner = PersistentAllocator.init(std.testing.io, backing.allocator());
    defer owner.deinit();
    const a = try owner.suballocator("fallback");
    var memory = try a.alloc(u8, 8);
    @memset(memory, 0x42);
    memory = try a.realloc(memory, 128);
    for (memory[0..8]) |byte| try std.testing.expectEqual(0x42, byte);
    a.free(memory);
    if (enabled) {
        const s = owner.state.entries.get("fallback").?.snapshot();
        try std.testing.expectEqual(136, s.allocated_bytes);
        try std.testing.expectEqual(136, s.freed_bytes);
        try std.testing.expectEqual(2, s.allocations);
        try std.testing.expectEqual(2, s.frees);
    }
    var arena = std.heap.ArenaAllocator.init((try owner.suballocator("arena")).allocator());
    _ = try arena.allocator().alloc(u8, 100);
    if (enabled) try std.testing.expect(owner.state.entries.get("arena").?.snapshot().current_bytes >= 100);
    arena.deinit();
    if (enabled) try std.testing.expectEqual(0, owner.state.entries.get("arena").?.snapshot().current_bytes);
}

test "cross-tag free reaches backing normally with negative accounting" {
    if (!enabled) return error.SkipZigTest;
    var owner = PersistentAllocator.init(std.testing.io, std.testing.allocator);
    defer owner.deinit();
    const a = try owner.suballocator("a");
    const b = try owner.suballocator("b");
    b.free(try a.alloc(u8, 16));
    try std.testing.expectEqual(16, owner.state.entries.get("a").?.snapshot().current_bytes);
    try std.testing.expectEqual(-16, owner.state.entries.get("b").?.snapshot().current_bytes);
}

test "concurrent proxy use and delayed peak publication preserve totals" {
    if (!enabled) return error.SkipZigTest;
    var owner = PersistentAllocator.init(std.testing.io, std.testing.allocator);
    defer owner.deinit();
    const Worker = struct {
        fn run(persistent: *PersistentAllocator) void {
            const parent = persistent.suballocator("threads") catch @panic("tag allocation failed");
            const allocator = parent.suballocator("worker") catch @panic("child allocation failed");
            for (0..200) |_| {
                const memory = allocator.alloc(u8, 16) catch @panic("allocation failed");
                allocator.free(memory);
            }
        }
    };
    var threads: [4]std.Thread = undefined;
    var started: usize = 0;
    defer for (threads[0..started]) |thread| thread.join();
    for (&threads) |*thread| {
        thread.* = try std.Thread.spawn(.{}, Worker.run, .{&owner});
        started += 1;
    }
    for (threads) |thread| thread.join();
    started = 0;
    const s = owner.state.entries.get("threads:worker").?.snapshot();
    try std.testing.expectEqual(12800, s.allocated_bytes);
    try std.testing.expectEqual(s.allocated_bytes, s.freed_bytes);
    try std.testing.expectEqual(0, s.current_bytes);
    try std.testing.expectEqual(800, s.allocations);
    try std.testing.expectEqual(800, s.frees);
    try std.testing.expect(s.peak_bytes >= 16 and s.peak_bytes <= 64);
    try std.testing.expectEqual(2, owner.state.entries.count());
    var entry: PersistentAllocator.Entry = .{ .backing = std.testing.allocator };
    // A growth's peak update can arrive after another thread has freed it.
    const previous = @atomicRmw(i64, &entry.stats.current_bytes, .Add, 100, .monotonic);
    entry.shrink(100);
    entry.peak(previous + 100);
    try std.testing.expectEqual(0, entry.snapshot().current_bytes);
    try std.testing.expectEqual(100, entry.snapshot().peak_bytes);
}

test "disabled proxies are the unchanged backing allocator with no metadata allocation" {
    if (enabled) return error.SkipZigTest;
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const backing = failing.allocator();
    var owner = PersistentAllocator.init(std.testing.io, backing);
    defer owner.deinit();
    const a = try owner.suballocator("anything");
    try std.testing.expectEqual(backing.ptr, a.allocator().ptr);
    try std.testing.expectEqual(backing.vtable, a.allocator().vtable);
    try std.testing.expectEqual(0, failing.alloc_index);
    try std.testing.expectEqual(0, @sizeOf(@FieldType(PersistentAllocator, "state")));
    // The owner carries the `std.Io` its lock needs (0.17) besides the backing allocator.
    try std.testing.expectEqual(@sizeOf(std.mem.Allocator) + @sizeOf(std.Io), @sizeOf(PersistentAllocator));
}

test "deinit releases metadata but leaves outstanding application allocations alone" {
    var owner = PersistentAllocator.init(std.testing.io, std.testing.allocator);
    const proxy = try owner.suballocator("outstanding");
    const memory = try proxy.alloc(u8, 32);
    owner.deinit();
    // After owner teardown no proxy may be used. Its backing allocation is
    // still caller-owned; freeing it directly also makes a double free visible.
    std.testing.allocator.free(memory);
}

test "runtime paths are owned, composed, and interned with independent counters" {
    var owner = PersistentAllocator.init(std.testing.io, std.testing.allocator);
    defer owner.deinit();
    var name = [_]u8{'a'};
    const a = try owner.suballocator(&name);
    name[0] = 'b';
    const b = try owner.suballocator(&name);
    name[0] = 'x';
    const Consumer = struct {
        fn op(parent: TaggedAllocator) !TaggedAllocator {
            var suffix = [_]u8{ 'o', 'p' };
            const child = try parent.suballocator(&suffix);
            @memset(&suffix, 'x');
            return child;
        }
    };
    const ac = try Consumer.op(a);
    const bc = try Consumer.op(b);
    const parent_memory = try a.alloc(u8, 7);
    defer a.free(parent_memory);
    const memory = try ac.dupe(u8, "hello");
    defer ac.free(memory);
    const external = try b.allocatorFor("op");
    external.free(try bc.alloc(u8, 9));
    try std.testing.expectEqual(ac.allocator().ptr, (try owner.allocatorFor("a:op")).ptr);
    try std.testing.expectEqual(bc.allocator().ptr, external.ptr);
    if (enabled) {
        try std.testing.expectEqual(7, owner.state.entries.get("a").?.snapshot().allocated_bytes);
        try std.testing.expectEqual(5, owner.state.entries.get("a:op").?.snapshot().allocated_bytes);
        try std.testing.expectEqual(9, owner.state.entries.get("b:op").?.snapshot().allocated_bytes);
        try std.testing.expectEqual(0, owner.state.entries.get("b").?.snapshot().allocated_bytes);
    }
    // Delimiters are literal: direct paths and nested paths share an entry.
    const empty = try owner.suballocator("");
    try std.testing.expectEqual((try empty.allocatorFor("op")).ptr, (try owner.allocatorFor(":op")).ptr);
    try std.testing.expectEqual((try a.allocatorFor("")).ptr, (try owner.allocatorFor("a:")).ptr);
}

fn childAcquisitionFailure(backing: std.mem.Allocator) !void {
    var owner = PersistentAllocator.init(std.testing.io, backing);
    defer owner.deinit();
    const parent = try owner.suballocator("parent");
    const child = try parent.suballocator("child");
    const bytes = try child.alloc(u8, 1);
    child.free(bytes);
}

test "child acquisition is failure atomic and repeated paths allocate nothing" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, childAcquisitionFailure, .{});
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var owner = PersistentAllocator.init(std.testing.io, failing.allocator());
    defer owner.deinit();
    const parent = try owner.suballocator("parent");
    const child = try parent.suballocator("child");
    failing.fail_index = failing.alloc_index;
    try std.testing.expectEqual(child.allocator().ptr, (try parent.allocatorFor("child")).ptr);
    try std.testing.expectEqual(child.allocator().ptr, (try owner.allocatorFor("parent:child")).ptr);
    if (enabled) {
        try std.testing.expectError(error.OutOfMemory, parent.suballocator("new"));
        try std.testing.expectEqual(2, owner.state.entries.count());
    } else {
        _ = try parent.allocatorFor("new");
        try std.testing.expectEqual(0, failing.alloc_index);
        try std.testing.expectEqual(@sizeOf(std.mem.Allocator), @sizeOf(TaggedAllocator));
    }
}

test "tagged forwarding preserves typed, sentinel and alignment contracts" {
    // page_allocator backing: the 0.17 testing SafeAllocator never resizes in
    // place, and this test asserts same-length resize/remap keep the slice.
    var owner = PersistentAllocator.init(std.testing.io, std.heap.page_allocator);
    defer owner.deinit();
    const a = try owner.suballocator("typed");
    const object = try a.create(u64);
    a.destroy(object);
    const sentinel = try a.allocSentinel(u8, 5, 0);
    try std.testing.expectEqual(0, sentinel[5]);
    a.free(sentinel);
    const z = try a.dupeSentinel(u8, "hello", 0);
    try std.testing.expectEqualStrings("hello", z);
    a.free(z);
    const options = try a.allocWithOptions(u8, 3, .@"64", 42);
    try std.testing.expectEqual(42, options[3]);
    try std.testing.expectEqual(0, @intFromPtr(options.ptr) % 64);
    a.free(options);
    const explicit = try a.allocWithOptionsRetAddr(u32, 3, null, null, 123);
    a.free(explicit);
    const aligned = try a.alignedAlloc(u16, .@"64", 4);
    a.free(aligned);
    const advanced = try a.allocAdvancedWithRetAddr(u16, .@"64", 4, 123);
    a.free(advanced);
    var memory = try a.alloc(u32, 2);
    memory = try a.reallocAdvanced(memory, 4, 123);
    // A same-length resize/remap must preserve the slice.
    try std.testing.expect(a.resize(memory, memory.len));
    memory = a.remap(memory, memory.len) orelse return error.UnexpectedRemapFailure;
    a.free(memory);
    if (enabled) try std.testing.expectEqual(0, owner.state.entries.get("typed").?.snapshot().current_bytes);
}
