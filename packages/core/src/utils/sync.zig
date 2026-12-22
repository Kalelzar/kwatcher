// This file is part of the kwatcher project.
//
// Copyright (C) 2026 Borislav Atanasov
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

//! Synchronisation primitives built directly on `std.Io`'s futex operations.
//!
//! `std.Io.Semaphore` is a mutex + condition pair, which puts two locks on
//! every post/wait. The event queue sits on the hot path of every dispatch,
//! so it keeps the futex-and-atomic shape the old `std.Thread.Semaphore` had.
const std = @import("std");
const Io = std.Io;

pub const SemaphoreOptions = struct {
    /// Skip the `futexWake` syscall in `post` when no waiter has announced
    /// itself. The announce/recheck handshake is seq_cst on both sides, so a
    /// waiter can never park without the poster seeing it.
    lazy_wake: bool = true,
    /// Bounded spin on the permit count before parking. A spinning waiter is
    /// handed a permit without either side entering the kernel; each
    /// iteration is one load plus a pause instruction. 0 parks at once.
    spin: u32 = 0,
    /// Give the counter its own cache line so posters and waiters of one
    /// semaphore do not false-share with neighbouring fields.
    padded: bool = true,
};

/// Counting semaphore on `io.futexWait`/`io.futexWake`: atomic fast path, kernel
/// only when a waiter actually parks. Cancelable, uncancelable and timed waits.
pub fn Semaphore(comptime options: SemaphoreOptions) type {
    const alignment: std.mem.Alignment = if (options.padded) .fromByteUnits(std.atomic.cache_line) else .of(u32);
    return struct {
        permits: std.atomic.Value(u32) align(alignment.toByteUnits()),
        waiters: std.atomic.Value(u32) = .init(0),
        /// Waiters in `waitNTimeout`. While there are any, posts wake every
        /// waiter: a batch waiter woken without enough permits goes back to
        /// sleep, so a single wake handed to it could leave a single-permit
        /// waiter asleep next to a permit it could take.
        batch_waiters: std.atomic.Value(u32) = .init(0),

        const Self = @This();
        pub const opts = options;

        pub fn init(permits: u32) Self {
            return .{ .permits = .init(permits) };
        }

        pub fn tryWait(s: *Self) bool {
            var current = s.permits.load(.monotonic);
            while (current > 0) {
                current = s.permits.cmpxchgWeak(current, current - 1, .acquire, .monotonic) orelse return true;
            }
            return false;
        }

        /// Take `n` permits at once, or none.
        pub fn tryWaitN(s: *Self, n: u32) bool {
            var current = s.permits.load(.monotonic);
            while (current >= n) {
                current = s.permits.cmpxchgWeak(current, current - n, .acquire, .monotonic) orelse return true;
            }
            return false;
        }

        /// `tryWait` preceded by the configured spin.
        fn trySpin(s: *Self) bool {
            var i: u32 = 0;
            while (i < options.spin) : (i += 1) {
                if (s.permits.load(.monotonic) > 0 and s.tryWait()) return true;
                std.atomic.spinLoopHint();
            }
            return s.tryWait();
        }

        /// Announce before parking (lazy wake) and re-check: pairs with the
        /// `permits += 1; load waiters` order in `post`.
        fn announce(s: *Self) bool {
            if (!options.lazy_wake) return false;
            _ = s.waiters.fetchAdd(1, .seq_cst);
            if (s.tryWait()) {
                _ = s.waiters.fetchSub(1, .seq_cst);
                return true;
            }
            return false;
        }

        fn retract(s: *Self) void {
            if (options.lazy_wake) _ = s.waiters.fetchSub(1, .seq_cst);
        }

        pub fn wait(s: *Self, io: Io) Io.Cancelable!void {
            while (true) {
                if (s.trySpin()) return;
                if (s.announce()) return;
                defer s.retract();
                try io.futexWait(u32, &s.permits.raw, 0);
            }
        }

        pub fn waitUncancelable(s: *Self, io: Io) void {
            while (true) {
                if (s.trySpin()) return;
                if (s.announce()) return;
                defer s.retract();
                io.futexWaitUncancelable(u32, &s.permits.raw, 0);
            }
        }

        pub const WaitTimeoutError = Io.Timeout.Error || Io.Cancelable;

        pub fn waitTimeout(s: *Self, io: Io, timeout: Io.Timeout) WaitTimeoutError!void {
            const deadline = timeout.toTimestamp(io);
            while (true) {
                if (s.trySpin()) return;
                if (s.announce()) return;
                defer s.retract();
                if (deadline) |d| {
                    if (Io.Clock.Timestamp.now(io, d.clock).durationTo(d).raw.toNanoseconds() <= 0) return error.Timeout;
                    try io.futexWaitTimeout(u32, &s.permits.raw, 0, .{ .deadline = d });
                } else {
                    try io.futexWait(u32, &s.permits.raw, 0);
                }
            }
        }

        /// Take `n` permits at once, waiting for them until the timeout.
        /// Never holds a partial count while waiting (hold-and-wait between
        /// batch waiters could pin every permit with nothing left to post
        /// them back); it sleeps until the count changes and retries.
        pub fn waitNTimeout(s: *Self, io: Io, n: u32, timeout: Io.Timeout) WaitTimeoutError!void {
            if (n == 1) return s.waitTimeout(io, timeout);
            if (s.tryWaitN(n)) return;
            const deadline = timeout.toTimestamp(io);
            // Announce before re-reading the count: pairs with
            // `permits += k; load batch_waiters` in post/postN.
            _ = s.batch_waiters.fetchAdd(1, .seq_cst);
            defer _ = s.batch_waiters.fetchSub(1, .seq_cst);
            while (true) {
                const current = s.permits.load(.seq_cst);
                if (current >= n) {
                    if (s.permits.cmpxchgWeak(current, current - n, .acquire, .monotonic) == null) return;
                    continue;
                }
                // Sleep until the count moves off `current` (any post).
                if (deadline) |d| {
                    if (Io.Clock.Timestamp.now(io, d.clock).durationTo(d).raw.toNanoseconds() <= 0) return error.Timeout;
                    try io.futexWaitTimeout(u32, &s.permits.raw, current, .{ .deadline = d });
                } else {
                    try io.futexWait(u32, &s.permits.raw, current);
                }
            }
        }

        pub fn waitTimeoutNs(s: *Self, io: Io, timeout_ns: u64) WaitTimeoutError!void {
            return s.waitTimeout(io, .{ .duration = .{ .raw = .fromNanoseconds(@intCast(timeout_ns)), .clock = .awake } });
        }

        pub fn post(s: *Self, io: Io) void {
            s.postN(io, 1);
        }

        /// `n` posts with one wake (of up to `n` waiters, or of everyone
        /// while a batch waiter is parked; see `batch_waiters`).
        pub fn postN(s: *Self, io: Io, n: u32) void {
            if (n == 0) return;
            _ = s.permits.fetchAdd(n, .seq_cst);
            if (s.batch_waiters.load(.seq_cst) > 0) {
                io.futexWake(u32, &s.permits.raw, std.math.maxInt(u32));
            } else if (!options.lazy_wake or s.waiters.load(.seq_cst) > 0) {
                io.futexWake(u32, &s.permits.raw, n);
            }
        }
    };
}

/// The plain, unpadded, eager-wake semaphore (the pre-0.17-port shape).
pub const FutexSemaphore = Semaphore(.{ .lazy_wake = false, .spin = 0, .padded = false });

pub const RecursiveMutex = struct {
    inner: Io.Mutex = .init,
    owner: std.atomic.Value(std.Thread.Id) = .init(0),
    depth: usize = 0,

    pub const init: RecursiveMutex = .{};

    pub fn lock(m: *RecursiveMutex, io: Io) Io.Cancelable!void {
        const me = std.Thread.getCurrentId();
        if (m.owner.load(.acquire) == me) {
            m.depth += 1;
            return;
        }
        try m.inner.lock(io);
        m.owner.store(me, .release);
        m.depth = 1;
    }

    pub fn lockUncancelable(m: *RecursiveMutex, io: Io) void {
        const me = std.Thread.getCurrentId();
        if (m.owner.load(.acquire) == me) {
            m.depth += 1;
            return;
        }
        m.inner.lockUncancelable(io);
        m.owner.store(me, .release);
        m.depth = 1;
    }

    /// Takes the lock if that needs no waiting.
    pub fn tryLock(m: *RecursiveMutex) bool {
        const me = std.Thread.getCurrentId();
        if (m.owner.load(.acquire) == me) {
            m.depth += 1;
            return true;
        }
        if (!m.inner.tryLock()) return false;
        m.owner.store(me, .release);
        m.depth = 1;
        return true;
    }

    pub fn unlock(m: *RecursiveMutex, io: Io) void {
        std.debug.assert(m.owner.load(.acquire) == std.Thread.getCurrentId());
        m.depth -= 1;
        if (m.depth == 0) {
            m.owner.store(0, .release);
            m.inner.unlock(io);
        }
    }
};

test "recursive mutex re-enters on the owning thread" {
    const io = std.testing.io;
    var m: RecursiveMutex = .init;
    try m.lock(io);
    try m.lock(io);
    m.unlock(io);
    try std.testing.expect(!m.inner.tryLock());
    m.unlock(io);
    try std.testing.expect(m.inner.tryLock());
    try std.testing.expect(!m.tryLock());
    m.inner.unlock(io);
    try std.testing.expect(m.tryLock());
    try std.testing.expect(m.tryLock());
    m.unlock(io);
    try std.testing.expect(!m.inner.tryLock());
    m.unlock(io);
    try std.testing.expect(m.inner.tryLock());
    m.inner.unlock(io);
}

test "semaphore permits round-trip" {
    const io = std.testing.io;
    var s: FutexSemaphore = .init(1);
    try s.wait(io);
    try std.testing.expect(!s.tryWait());
    try std.testing.expectError(error.Timeout, s.waitTimeoutNs(io, 1_000_000));
    s.post(io);
    try s.waitTimeoutNs(io, 1_000_000);
}
