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
const metac = @import("meta_compat.zig");
const Io = std.Io;
const sync = @import("sync.zig");

/// Tuning knobs for `StaticStrictWith`. Turn them in this order:
///
/// 1. Capacity (the `init` buffers, a power of two). It only buys burst
///    absorption: once the ring is full, latency is backlog divided by
///    consumer throughput, whatever the implementation does.
/// 2. `consumer_spin`. A consumer that finds the ring empty spins this many
///    iterations on the `used` count before parking, so the next push is
///    handed over without a futex syscall on either side. Measured on the
///    runtime's shape (32 producers, 2 consumers, unsaturated): 32 spins
///    take the handoff from 5 us to 3 us median with no measurable idle
///    cost; 256 spins reach 2 us median and 11 us p99 but add roughly
///    45 us of CPU per wake-up when the consumer is otherwise idle. Set 0
///    for daemons that are idle most of the time (a 1:1 publisher/consumer
///    pair such as kwatcher-afk gains nothing from spinning). Correctness
///    never depends on it.
/// 3. `lazy_wake`. Leave on. It skips the wake syscall when no waiter is
///    parked; turning it off is only useful to rule the handshake out while
///    debugging a suspected lost wake-up.
/// 4. `producer_spin`. Leave at 0. A producer only waits when the ring is
///    full, which in a server means overload; spinning there steals the
///    consumers' cycles (5x CPU per item, 16% less throughput in the
///    overload benchmark). It is for throughput pipelines with idle cores,
///    where it tripled 16:2 throughput in the benchmark.
///
/// With eight or more concurrently popping consumers `std.Io.Queue` is the
/// better structure (fair, batched under a mutex, about 2x faster at 16:16);
/// this ring is built for few consumers and many producers.
pub const StrictOptions = struct {
    consumer_spin: u32 = 32,
    producer_spin: u32 = 0,
    lazy_wake: bool = true,
};

/// A thread-safe, bounded MPMC ring queue over caller-owned buffers. Lock-free
/// claims, futex semaphores for blocking, and lap-tagged slot sequences
/// (Vyukov) so a slot is only ever written for exactly the lap a producer
/// claimed and only ever read for exactly the lap a consumer claimed.
///
/// Shape (per instance): `used` and `free` semaphores, the consumer-only
/// `head` counter and the producer-only `tail` counter each sit on their own
/// cache line, so the two sides never false-share. Per slot: one `u32`
/// sequence. The 64-bit position counters never wrap in practice; the
/// sequences compare positions truncated to 32 bits, which is unambiguous
/// for rings up to 2^31 slots.
///
/// Protocol. Producers `free.wait`, claim `tail += 1`, spin until the slot's
/// sequence equals their position (the previous lap's consumer is done),
/// write, publish `pos + 1`, `used.post`. Consumers `used.wait`, claim
/// `head += 1`, spin until the sequence equals `pos + 1`, read, re-arm
/// `pos + capacity`, `free.post`. The semaphore token a consumer holds is
/// what makes the unconditional claim safe: it guarantees some producer has
/// published or is between claim and publish, and claims hand out positions
/// in order, so a claimed position is always backed. Both spins are bounded
/// by the progress of one specific peer that is not blocked on anything.
///
/// Compared to the previous head|len header with a pop CAS: consumers no
/// longer retry against a word producers mutate, which fixes fairness
/// under many consumers and the mid-contention band; the CAS design's three
/// historical bugs (overwrite of an unread slot, stale-snapshot livelock,
/// lap-ambiguous duplicate) were all consequences of reading a slot before
/// winning the claim, which this order does not do.
pub fn StaticStrictWith(comptime T: type, comptime options: StrictOptions) type {
    const Sem = sync.Semaphore;
    return struct {
        used: Sem(.{ .lazy_wake = options.lazy_wake, .spin = options.consumer_spin }),
        free: Sem(.{ .lazy_wake = options.lazy_wake, .spin = options.producer_spin }),
        /// Next position a consumer claims.
        head: std.atomic.Value(u64) align(std.atomic.cache_line),
        /// Next position a producer claims.
        tail: std.atomic.Value(u64) align(std.atomic.cache_line),
        buffer: []T,
        /// Per-slot lap sequence: writable for position P when == P,
        /// readable when == P + 1, re-armed to P + capacity on pop.
        occupancy: []u32,
        mask: u32,

        const Self = @This();

        /// The element type of the occupancy buffer expected by `init`.
        pub const Occupancy = u32;
        pub const opts = options;

        /// Initialize a new queue backed by a buffer.
        ///
        /// `buffer.len` must be a power of two, at most 2^31.
        pub fn init(buffer: []T, occupancy_buffer: []u32) Self {
            std.debug.assert(buffer.len == occupancy_buffer.len);
            std.debug.assert(std.math.isPowerOfTwo(buffer.len));
            std.debug.assert(buffer.len <= std.math.maxInt(u32) / 2 + 1);
            for (occupancy_buffer, 0..) |*seq, i| seq.* = @intCast(i);
            return .{
                .used = .init(0),
                .free = .init(@intCast(buffer.len)),
                .head = .init(0),
                .tail = .init(0),
                .buffer = buffer,
                .occupancy = occupancy_buffer,
                .mask = @intCast(buffer.len - 1),
            };
        }

        /// Events note when they were queued. Taken before waiting for a
        /// slot, so a full queue counts as waiting.
        const stamps = switch (@typeInfo(T)) {
            .@"struct", .@"union", .@"enum" => @hasDecl(T, "stampEnqueued"),
            else => false,
        };

        inline fn stamped(io: Io, data: T) T {
            if (comptime !stamps) return data;
            var item = data;
            item.stampEnqueued(Io.Clock.awake.now(io));
            return item;
        }

        /// Blocks until a slot is free. A cancelation point.
        pub fn push(self: *Self, io: Io, data: T) Io.Cancelable!*T {
            const item = stamped(io, data);
            try self.free.wait(io);
            defer self.used.post(io);
            return &self.buffer[self.pushOne(item)];
        }

        /// `push` that never acknowledges cancelation (shutdown/poison paths).
        pub fn pushUncancelable(self: *Self, io: Io, data: T) *T {
            const item = stamped(io, data);
            self.free.waitUncancelable(io);
            defer self.used.post(io);
            return &self.buffer[self.pushOne(item)];
        }

        pub fn tryPush(self: *Self, io: Io, data: T, timeout_ns: u64) !*T {
            const item = stamped(io, data);
            self.free.waitTimeoutNs(io, timeout_ns) catch |e| switch (e) {
                error.Timeout => return error.WouldBlock,
                error.Canceled => |c| return c,
            };
            defer self.used.post(io);
            return &self.buffer[self.pushOne(item)];
        }

        /// Push all of `items` or none: waits up to `timeout_ns` for room for
        /// all of them, then claims consecutive slots and wakes consumers with
        /// one post. `error.WouldBlock` if there wasn't room in time.
        pub fn tryPushMany(self: *Self, io: Io, items: []const T, timeout_ns: u64) !void {
            if (items.len == 0) return;
            if (items.len > self.buffer.len) return error.WouldBlock;
            const n: u32 = @intCast(items.len);
            const now = if (comptime stamps) Io.Clock.awake.now(io) else {};

            if (!self.free.tryWaitN(n)) {
                if (timeout_ns == 0) return error.WouldBlock;
                // All n at once or nothing; see Semaphore.waitNTimeout.
                self.free.waitNTimeout(io, n, .{ .duration = .{
                    .raw = .fromNanoseconds(@intCast(timeout_ns)),
                    .clock = .awake,
                } }) catch |e| return switch (e) {
                    error.Timeout => error.WouldBlock,
                    error.Canceled => |c| c,
                };
            }

            const first = self.tail.fetchAdd(n, .acq_rel);
            for (items, 0..) |data, i| {
                var item = data;
                if (comptime stamps) item.stampEnqueued(now);
                _ = self.publish(@truncate(first + i), item);
            }
            self.used.postN(io, n);
        }

        fn pushOne(self: *Self, data: T) usize {
            return self.publish(@truncate(self.tail.fetchAdd(1, .acq_rel)), data);
        }

        fn publish(self: *Self, pos: u32, data: T) usize {
            const index: usize = pos & self.mask;
            while (@atomicLoad(u32, &self.occupancy[index], .acquire) != pos) std.atomic.spinLoopHint();
            self.buffer[index] = data;
            @atomicStore(u32, &self.occupancy[index], pos +% 1, .release);
            return index;
        }

        /// Blocks until an item is available. A cancelation point.
        pub fn pop(self: *Self, io: Io) Io.Cancelable!T {
            try self.used.wait(io);
            defer self.free.post(io);
            return self.popOne();
        }

        /// Returns null on timeout or when the wait is canceled.
        pub fn tryPop(self: *Self, io: Io, timeout_ns: u64) ?T {
            self.used.waitTimeoutNs(io, timeout_ns) catch return null;
            defer self.free.post(io);
            return self.popOne();
        }

        fn popOne(self: *Self) T {
            const cap: u32 = @intCast(self.buffer.len);
            const pos: u32 = @truncate(self.head.fetchAdd(1, .acq_rel));
            const index: usize = pos & self.mask;
            while (@atomicLoad(u32, &self.occupancy[index], .acquire) != pos +% 1) std.atomic.spinLoopHint();
            const slot = self.buffer[index];
            @atomicStore(u32, &self.occupancy[index], pos +% cap, .release);
            return slot;
        }

        /// Return if the queue is empty.
        /// This is flaky at best and is best used as a
        /// heuristic.
        pub fn empty(self: *Self) bool {
            return self.tail.load(.acquire) == self.head.load(.acquire);
        }

        /// Peek at the next element in the queue if any.
        /// This is flaky at best and is best used as a
        /// heuristic.
        pub fn peek(self: *Self) ?T {
            const pos: u32 = @truncate(self.head.load(.acquire));
            const index: usize = pos & self.mask;
            if (@atomicLoad(u32, &self.occupancy[index], .acquire) != pos +% 1) return null;
            return self.buffer[index];
        }

        /// Skips over the first element, requeing it to the back.
        pub fn skip(self: *Self, io: Io) Io.Cancelable!?*T {
            if (self.empty()) return null;
            return try self.push(io, try self.pop(io));
        }
    };
}

/// `StaticStrictWith` at the default knobs.
pub fn StaticStrict(comptime T: type) type {
    return StaticStrictWith(T, .{});
}

/// Compatibility spelling from the head|len-header era. The header word is
/// gone (positions are 64-bit counters, sequences are `u32`), so `Header`
/// is only checked, not used.
pub fn StaticStrictHeader(comptime T: type, comptime Header: type) type {
    const info = @typeInfo(Header).int;
    comptime std.debug.assert(info.signedness == .unsigned and info.bits >= 32);
    return StaticStrict(T);
}

test "tryPushMany is all-or-nothing and keeps order" {
    const io = std.testing.io;
    const Q = StaticStrict(u64);
    var buf: [8]u64 = undefined;
    var occ: [8]Q.Occupancy = undefined;
    var q = Q.init(&buf, &occ);

    try q.tryPushMany(io, &.{ 1, 2, 3, 4, 5 }, 0);
    // 3 free slots: a batch of 4 takes nothing
    try std.testing.expectError(error.WouldBlock, q.tryPushMany(io, &.{ 6, 7, 8, 9 }, 0));
    try q.tryPushMany(io, &.{ 6, 7, 8 }, 0);
    try std.testing.expectError(error.WouldBlock, q.tryPushMany(io, &.{9}, 1000));
    for (1..9) |i| try std.testing.expectEqual(@as(u64, i), try q.pop(io));
    try std.testing.expect(q.empty());
}

test "every push stamps an event that can be stamped, and only the queued copy" {
    const io = std.testing.io;
    const Item = struct {
        n: u32,
        at: ?Io.Timestamp = null,

        pub fn stampEnqueued(self: *@This(), now: Io.Timestamp) void {
            self.at = now;
        }
    };
    const Q = StaticStrict(Item);
    var buf: [8]Item = undefined;
    var occ: [8]Q.Occupancy = undefined;
    var q = Q.init(&buf, &occ);

    const before = Io.Clock.awake.now(io);
    const items = [_]Item{ .{ .n = 3 }, .{ .n = 4 } };
    _ = try q.push(io, .{ .n = 0 });
    _ = q.pushUncancelable(io, .{ .n = 1 });
    _ = try q.tryPush(io, .{ .n = 2 }, 0);
    try q.tryPushMany(io, &items, 0);
    for (0..5) |i| {
        const item = try q.pop(io);
        try std.testing.expectEqual(i, item.n);
        try std.testing.expect(item.at.?.nanoseconds >= before.nanoseconds);
    }
    try std.testing.expectEqual(null, items[0].at);
}

test "the time spent waiting for a free slot is after the stamp" {
    const io = std.testing.io;
    const Item = struct {
        at: ?Io.Timestamp = null,

        pub fn stampEnqueued(self: *@This(), now: Io.Timestamp) void {
            self.at = now;
        }
    };
    const Q = StaticStrict(Item);
    var buf: [2]Item = undefined;
    var occ: [2]Q.Occupancy = undefined;
    var q = Q.init(&buf, &occ);
    _ = try q.push(io, .{});
    _ = try q.push(io, .{});

    const Consumer = struct {
        fn run(queue: *Q, popped: *Io.Timestamp) void {
            io.sleep(.fromMilliseconds(20), .awake) catch {};
            popped.* = Io.Clock.awake.now(io);
            _ = queue.pop(io) catch unreachable;
        }
    };
    var popped: Io.Timestamp = undefined;
    const thrd = try std.Thread.spawn(.{}, Consumer.run, .{ &q, &popped });
    _ = try q.push(io, .{});
    thrd.join();
    _ = try q.pop(io);
    const last = try q.pop(io);
    try std.testing.expect(last.at.?.nanoseconds < popped.nanoseconds);
}

test "tryPushMany waits for room within its timeout" {
    const io = std.testing.io;
    const Q = StaticStrict(u64);
    var buf: [4]u64 = undefined;
    var occ: [4]Q.Occupancy = undefined;
    var q = Q.init(&buf, &occ);
    try q.tryPushMany(io, &.{ 1, 2, 3, 4 }, 0);

    const Consumer = struct {
        fn run(queue: *Q, out: *[4]u64) void {
            for (out) |*o| {
                io.sleep(.fromMilliseconds(2), .awake) catch {};
                o.* = queue.pop(io) catch unreachable;
            }
        }
    };
    var got: [4]u64 = undefined;
    const thrd = try std.Thread.spawn(.{}, Consumer.run, .{ &q, &got });
    try q.tryPushMany(io, &.{ 5, 6, 7 }, std.time.ns_per_s * 5);
    thrd.join();
    try std.testing.expectEqualSlices(u64, &.{ 1, 2, 3, 4 }, &got);
    for (5..8) |i| try std.testing.expectEqual(@as(u64, i), try q.pop(io));
}

test "concurrent consumers do not livelock on a shared head slot" {
    // Regression from the CAS era (a stale header snapshot spun on a slot a
    // sibling had emptied until the ring wrapped). The claim-first protocol
    // has no snapshot, but a tiny ring with competing consumers is still the
    // interleaving that exposes any accounting error, so it stays.
    const Q = StaticStrictHeader(u64, u64);
    const ops_per_producer = 20_000;
    const n_producers = 2;
    const n_consumers = 2;

    var buf: [4]u64 = undefined;
    var occ: [4]Q.Occupancy = undefined;
    var q = Q.init(&buf, &occ);

    const Ctx = struct {
        fn produce(queue: *Q) void {
            var i: u64 = 1;
            while (i <= ops_per_producer) : (i += 1) {
                _ = queue.push(std.testing.io, i) catch unreachable;
            }
        }
        fn consume(queue: *Q, acc: *u64) void {
            var got: usize = 0;
            var sum: u64 = 0;
            while (got < ops_per_producer) : (got += 1) {
                sum += queue.pop(std.testing.io) catch unreachable;
            }
            acc.* = sum;
        }
    };

    var sums: [n_consumers]u64 = @splat(0);
    var threads: [n_producers + n_consumers]std.Thread = undefined;
    for (0..n_consumers) |i| threads[i] = try std.Thread.spawn(.{}, Ctx.consume, .{ &q, &sums[i] });
    for (0..n_producers) |i| threads[n_consumers + i] = try std.Thread.spawn(.{}, Ctx.produce, .{&q});
    for (&threads) |*t| t.join();

    var total: u64 = 0;
    for (sums) |s| total += s;
    const expected: u64 = n_producers * (ops_per_producer * (ops_per_producer + 1) / 2);
    try std.testing.expectEqual(expected, total);
}

test "every knob setting keeps the accounting under many producers and consumers" {
    const settings = [_]StrictOptions{
        .{},
        .{ .consumer_spin = 0, .lazy_wake = false },
        .{ .consumer_spin = 256, .producer_spin = 64 },
    };
    inline for (settings) |o| {
        const Q = StaticStrictWith(u64, o);
        const per = 5_000;
        var buf: [8]u64 = undefined;
        var occ: [8]Q.Occupancy = undefined;
        var q = Q.init(&buf, &occ);
        const Ctx = struct {
            fn produce(queue: *Q, id: u64) void {
                var i: u64 = 1;
                while (i <= per) : (i += 1) _ = queue.push(std.testing.io, id * per + i) catch unreachable;
            }
            fn consume(queue: *Q, acc: *u64) void {
                var sum: u64 = 0;
                var got: usize = 0;
                while (got < per) : (got += 1) sum += queue.pop(std.testing.io) catch unreachable;
                acc.* = sum;
            }
        };
        var sums: [4]u64 = @splat(0);
        var threads: [8]std.Thread = undefined;
        for (0..4) |i| threads[i] = try std.Thread.spawn(.{}, Ctx.consume, .{ &q, &sums[i] });
        for (0..4) |i| threads[4 + i] = try std.Thread.spawn(.{}, Ctx.produce, .{ &q, @as(u64, i) });
        for (&threads) |*t| t.join();
        var total: u64 = 0;
        for (sums) |s| total += s;
        var expected: u64 = 0;
        for (0..4) |id| {
            var k: u64 = 1;
            while (k <= per) : (k += 1) expected += id * per + k;
        }
        try std.testing.expectEqual(expected, total);
        try std.testing.expect(q.empty());
    }
}

test "tryPushMany keeps the permit accounting exact under contention" {
    // Mixed batch and single producers on a tiny ring, so batches constantly
    // hit a full queue: zero-timeout batches retry, tiny-timeout batches
    // collect some permits one at a time and must hand them all back. At the
    // end every permit has to be where it started.
    const settings = [_]StrictOptions{
        .{},
        .{ .consumer_spin = 0, .lazy_wake = false },
        .{ .consumer_spin = 256, .producer_spin = 64 },
    };
    inline for (settings) |o| {
        const Q = StaticStrictWith(u64, o);
        const cap = 4;
        const per = 4_000; // items per producer
        const n_producers = 4;
        const n_consumers = 3;
        var buf: [cap]u64 = undefined;
        var occ: [cap]Q.Occupancy = undefined;
        var q = Q.init(&buf, &occ);

        const Ctx = struct {
            fn produce(queue: *Q, id: u64) void {
                const io = std.testing.io;
                var batch: [cap]u64 = undefined;
                var next: u64 = 1;
                var round: u64 = 0;
                while (next <= per) : (round += 1) {
                    const size: u64 = @min(1 + (id + round) % cap, per - next + 1);
                    for (0..size) |i| batch[i] = id * per + next + i;
                    const items = batch[0..size];
                    switch ((id + round) % 4) {
                        // fail fast, retry
                        0 => while (true) {
                            queue.tryPushMany(io, items, 0) catch {
                                std.atomic.spinLoopHint();
                                continue;
                            };
                            break;
                        },
                        // tiny timeout: partial collection, then give back
                        1 => while (true) {
                            queue.tryPushMany(io, items, 1_000) catch continue;
                            break;
                        },
                        2 => queue.tryPushMany(io, items, std.time.ns_per_s * 10) catch unreachable,
                        else => for (items) |item| {
                            _ = queue.push(io, item) catch unreachable;
                        },
                    }
                    next += size;
                }
            }
            fn consume(queue: *Q, count: usize, acc: *u64) void {
                var sum: u64 = 0;
                for (0..count) |_| sum += queue.pop(std.testing.io) catch unreachable;
                acc.* = sum;
            }
        };

        const total_items = per * n_producers;
        var sums: [n_consumers]u64 = @splat(0);
        var threads: [n_consumers + n_producers]std.Thread = undefined;
        for (0..n_consumers) |i| {
            const count: usize = total_items / n_consumers + @as(usize, @intFromBool(i < total_items % n_consumers));
            threads[i] = try std.Thread.spawn(.{}, Ctx.consume, .{ &q, count, &sums[i] });
        }
        for (0..n_producers) |i| threads[n_consumers + i] = try std.Thread.spawn(.{}, Ctx.produce, .{ &q, @as(u64, i) });
        for (&threads) |*t| t.join();

        var total: u64 = 0;
        for (sums) |x| total += x;
        var expected: u64 = 0;
        for (0..n_producers) |id| {
            for (1..per + 1) |k| expected += id * per + k;
        }
        try std.testing.expectEqual(expected, total);
        try std.testing.expect(q.empty());
        try std.testing.expectEqual(@as(u32, cap), q.free.permits.load(.seq_cst));
        try std.testing.expectEqual(@as(u32, 0), q.used.permits.load(.seq_cst));
        try std.testing.expectEqual(@as(u32, 0), q.free.waiters.load(.seq_cst));
        try std.testing.expectEqual(@as(u32, 0), q.used.waiters.load(.seq_cst));
        try std.testing.expectEqual(q.head.load(.seq_cst), q.tail.load(.seq_cst));
    }
}

/// A thread-safe generic ring buffer queue backed by a static memory buffer.
/// This queue operates under a lock (mutex) but allows writers to clobber i.e
/// To not wait for the queue to have free space before pushing but just evicting
/// The first element.
pub fn StaticLenient(comptime T: type) type {
    return struct {
        io: Io,
        mutex: Io.Mutex = .init,
        used: Io.Semaphore = .{ .permits = 0 },
        buffer: []T,
        head: usize,
        len: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

        const Self = @This();

        /// Initialize a new queue backed by a buffer.
        pub fn init(io: Io, buffer: []T) Self {
            return .{
                .io = io,
                .buffer = buffer,
                .head = 0,
            };
        }

        /// Return if the queue is empty.
        pub fn empty(self: *Self) bool {
            return self.len.load(.acquire) == 0;
        }

        /// Peek at the next element in the queue if any.
        pub fn peek(self: *Self) ?T {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);

            const currentLen = self.len.load(.monotonic);
            if (currentLen == 0) return null;

            const headIdx = self.head;
            const head = self.buffer[headIdx];

            return head;
        }

        /// Peek at the last element in the queue if any.
        pub fn peekEnd(self: *Self) ?T {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);

            const currentLen = self.len.load(.monotonic);
            if (currentLen == 0) return null;

            const tailIdx = (self.head + currentLen - 1) % self.buffer.len;
            const tail = self.buffer[tailIdx];

            return tail;
        }

        /// Peek at the next element in the queue if any. Returns pointer
        pub fn peekPtr(self: *Self) ?*T {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);

            const currentLen = self.len.load(.monotonic);
            if (currentLen == 0) return null;

            const headIdx = self.head;

            return &self.buffer[headIdx];
        }

        /// Peek at the last element in the queue if any. Returns pointer
        pub fn peekEndPtr(self: *Self) ?*T {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);

            const currentLen = self.len.load(.monotonic);
            if (currentLen == 0) return null;

            const tailIdx = (self.head + currentLen - 1) % self.buffer.len;

            return &self.buffer[tailIdx];
        }

        /// Pop the next element in the queue if any.
        /// No memory is freed in the process.
        /// The head of the buffer is moved forward by 1 and the length is removed.
        /// This will block on a semaphore for an element before returning.
        /// Null is only returned upon a spurious wake-up.
        /// If you want immediate feedback use drain() instead.
        pub fn pop(self: *Self) ?T {
            self.used.wait(self.io) catch return null;
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);

            const currentLen = self.len.load(.monotonic);
            if (currentLen == 0) return null;

            const headIdx = self.head;
            self.head = (self.head + 1) % self.buffer.len;
            self.len.store(currentLen - 1, .monotonic);

            return self.buffer[headIdx];
        }

        /// Pop the next element in the queue if any.
        /// No memory is freed in the process.
        /// The head of the buffer is moved forward by 1 and the length is removed.
        /// If you want to block until an element is available use pop() instead.
        pub fn drain(self: *Self) ?T {
            self.used.waitTimeout(self.io, .{ .duration = .{ .raw = .fromNanoseconds(100), .clock = .awake } }) catch {
                return null;
            };
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);

            const currentLen = self.len.load(.monotonic);
            if (currentLen == 0) return null;

            const headIdx = self.head;
            const head = self.buffer[headIdx];
            self.head = (self.head + 1) % self.buffer.len;
            self.len.store(currentLen - 1, .monotonic);

            return head;
        }

        /// Pushes an element into the queue.
        /// If the static buffer is full, returns an error.WouldBlock.
        pub fn pushNoClobber(self: *Self, t: T) !void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);

            const currentLen = self.len.load(.monotonic);
            if (currentLen == self.buffer.len) {
                return error.WouldBlock;
            }

            const idx = (self.head + currentLen) % self.buffer.len;
            self.buffer[idx] = t;
            self.len.store(currentLen + 1, .monotonic);
            self.used.post(self.io);
        }

        /// Pushes an element into the queue.
        /// If the static buffer is full, returns the last element and replaces it.
        pub fn push(self: *Self, t: T) ?T {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);

            const currentLen = self.len.load(.monotonic);
            if (currentLen == self.buffer.len) {
                const old = self.buffer[self.head];
                self.buffer[self.head] = t;
                self.head = (self.head + 1) % self.buffer.len;
                return old;
            }

            const idx = (self.head + currentLen) % self.buffer.len;
            self.buffer[idx] = t;
            self.len.store(currentLen + 1, .monotonic);
            self.used.post(self.io);
            return null;
        }

        /// Skips over the first element, requeing it to the back.
        pub fn skip(self: *Self) void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);

            const currentLen = self.len.load(.monotonic);

            if (currentLen == 0) {
                return;
            }

            if (currentLen == self.buffer.len) {
                self.head = (self.head + 1) % self.buffer.len;
                return;
            }

            const idx = (self.head + currentLen) % self.buffer.len;
            self.buffer[idx] = self.buffer[self.head];
            self.head = (self.head + 1) % self.buffer.len;
        }
    };
}

// Ref all decls
comptime {
    metac.refAllDeclsRecursive(StaticStrict(u8));
    metac.refAllDeclsRecursive(StaticStrictHeader(u8, u32));
    metac.refAllDeclsRecursive(StaticStrictWith(u8, .{ .consumer_spin = 0, .lazy_wake = false }));
    metac.refAllDeclsRecursive(StaticLenient(u8));
}
