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

//! Settling deliveries after their handlers ran.
//!
//! A delivery can only be acknowledged on the connection that received it,
//! and that connection belongs to the consumer loop, while its handler runs
//! on any of the server's threads. Each consumer loop therefore owns a
//! `Settlements`: handlers report how a delivery went (`settle`), and the
//! loop sends what that amounts to (`next`) between its polls.
//!
//! Delivery tags count up from 1 on each connection, so the open deliveries
//! are a window of consecutive tags. Handlers finish in any order: whatever
//! is acked from the start of the window up to the first delivery that is
//! still running goes out as one ack with `multiple`; anything acked behind
//! that one is acked by itself, so that a slow handler doesn't use up the
//! prefetch window for the ones that are done.
//!
//! Tags start over on a new connection, where the broker redelivers whatever
//! was open. Everything here is therefore bound to a connection's number,
//! and reports for any other connection are dropped.

const std = @import("std");

pub const Outcome = enum {
    /// The handler is done with it.
    ack,
    /// The handler failed: the broker drops or dead-letters it.
    reject,
    /// No handler saw it: the broker hands it out again.
    requeue,
};

/// What the consumer loop has to tell the broker.
pub const Action = union(enum) {
    ack: struct { tag: u64, multiple: bool },
    reject: struct { tag: u64, requeue: bool },
};

pub const Settlements = struct {
    const State = enum { running, ack, reject, requeue, told };

    mutex: std.Io.Mutex = .init,
    /// The connection the window belongs to; 0 is none.
    connection: u64 = 0,
    /// The tag of `window[0]`.
    base: u64 = 0,
    window: std.ArrayList(State) = .empty,
    /// How many of the window's deliveries are still running.
    running: usize = 0,

    /// Forgets every delivery. Later reports are dropped, so this is safe
    /// while handlers still run.
    pub fn deinit(self: *Settlements, io: std.Io, allocator: std.mem.Allocator) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.window.deinit(allocator);
        self.window = .empty;
        self.connection = 0;
        self.running = 0;
    }

    /// Opens the delivery `tag` of `connection`. The first delivery of
    /// another connection drops what is left of the last one's.
    pub fn deliver(self: *Settlements, io: std.Io, allocator: std.mem.Allocator, connection: u64, tag: u64) !void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.connection != connection) {
            self.window.clearRetainingCapacity();
            self.running = 0;
            self.connection = connection;
        }
        if (self.window.items.len == 0) self.base = tag;
        if (tag < self.base + self.window.items.len) return error.DuplicateDeliveryTag;
        // Tags have no gaps on a broker; a skipped one isn't ours to settle.
        const index: usize = @intCast(tag - self.base);
        try self.window.ensureTotalCapacity(allocator, index + 1);
        while (self.window.items.len < index) self.window.appendAssumeCapacity(.told);
        self.window.appendAssumeCapacity(.running);
        self.running += 1;
    }

    /// Reports how a delivery went. Only its first report counts; one for
    /// another connection, or for a tag that isn't open, is dropped.
    pub fn settle(self: *Settlements, io: std.Io, connection: u64, tag: u64, outcome: Outcome) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.connection != connection or tag < self.base) return;
        const index = tag - self.base;
        if (index >= self.window.items.len) return;
        const state = &self.window.items[@intCast(index)];
        if (state.* != .running) return;
        state.* = switch (outcome) {
            .ack => .ack,
            .reject => .reject,
            .requeue => .requeue,
        };
        self.running -= 1;
    }

    /// Whether any delivery is still open: running, or not told yet.
    pub fn open(self: *Settlements, io: std.Io) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.running > 0 or self.window.items.len > 0;
    }

    /// The next thing to tell the broker, or null when that is all for now.
    /// It counts as told: a send only fails with its connection, and the
    /// broker then redelivers.
    pub fn next(self: *Settlements, io: std.Io) ?Action {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const window = self.window.items;

        // The run of finished deliveries at the start.
        var last: ?usize = null;
        var count: usize = 0;
        for (window, 0..) |state, i| switch (state) {
            .ack => {
                last = i;
                count += 1;
            },
            .told => {},
            .running, .reject, .requeue => break,
        };
        if (last) |i| {
            const tag = self.base + i;
            self.drop(i + 1);
            return .{ .ack = .{ .tag = tag, .multiple = count > 1 } };
        }

        for (window, 0..) |*state, i| {
            const action: Action = switch (state.*) {
                .running, .told => continue,
                .ack => .{ .ack = .{ .tag = self.base + i, .multiple = false } },
                .reject => .{ .reject = .{ .tag = self.base + i, .requeue = false } },
                .requeue => .{ .reject = .{ .tag = self.base + i, .requeue = true } },
            };
            state.* = .told;
            self.drop(0);
            return action;
        }
        return null;
    }

    /// Moves the window's start past its first `n` deliveries and every told
    /// one after them.
    fn drop(self: *Settlements, n: usize) void {
        const window = self.window.items;
        var end = n;
        while (end < window.len and window[end] == .told) end += 1;
        std.mem.copyForwards(State, window[0 .. window.len - end], window[end..]);
        self.window.shrinkRetainingCapacity(window.len - end);
        self.base += end;
    }
};

const testing = std.testing;

fn opened(s: *Settlements, connection: u64, tags: []const u64) !void {
    for (tags) |tag| try s.deliver(testing.io, testing.allocator, connection, tag);
}

test "finished deliveries go out as one ack up to the first one still running" {
    const io = testing.io;
    var s: Settlements = .{};
    defer s.deinit(io, testing.allocator);
    try opened(&s, 1, &.{ 1, 2, 3, 4, 5 });
    try testing.expectEqual(null, s.next(io));

    for ([_]u64{ 3, 1, 2 }) |tag| s.settle(io, 1, tag, .ack);
    try testing.expectEqual(Action{ .ack = .{ .tag = 3, .multiple = true } }, s.next(io).?);
    try testing.expectEqual(null, s.next(io));
    s.settle(io, 1, 4, .ack);
    try testing.expectEqual(Action{ .ack = .{ .tag = 4, .multiple = false } }, s.next(io).?);
    try testing.expect(s.open(io));
    s.settle(io, 1, 5, .ack);
    _ = s.next(io).?;
    try testing.expect(!s.open(io));
}

test "a slow handler doesn't hold back the ones behind it, and is never acked for them" {
    const io = testing.io;
    var s: Settlements = .{};
    defer s.deinit(io, testing.allocator);
    try opened(&s, 1, &.{ 1, 2, 3 });
    s.settle(io, 1, 2, .ack);
    s.settle(io, 1, 3, .ack);
    try testing.expectEqual(Action{ .ack = .{ .tag = 2, .multiple = false } }, s.next(io).?);
    try testing.expectEqual(Action{ .ack = .{ .tag = 3, .multiple = false } }, s.next(io).?);
    try testing.expectEqual(null, s.next(io));
    s.settle(io, 1, 1, .ack);
    try testing.expectEqual(Action{ .ack = .{ .tag = 1, .multiple = false } }, s.next(io).?);
    try testing.expect(!s.open(io));
}

test "a reject goes out by itself and splits the acks around it" {
    const io = testing.io;
    var s: Settlements = .{};
    defer s.deinit(io, testing.allocator);
    try opened(&s, 1, &.{ 1, 2, 3, 4, 5, 6 });
    for ([_]u64{ 1, 2, 4, 5 }) |tag| s.settle(io, 1, tag, .ack);
    s.settle(io, 1, 3, .reject);
    s.settle(io, 1, 6, .requeue);
    try testing.expectEqual(Action{ .ack = .{ .tag = 2, .multiple = true } }, s.next(io).?);
    try testing.expectEqual(Action{ .reject = .{ .tag = 3, .requeue = false } }, s.next(io).?);
    try testing.expectEqual(Action{ .ack = .{ .tag = 5, .multiple = true } }, s.next(io).?);
    try testing.expectEqual(Action{ .reject = .{ .tag = 6, .requeue = true } }, s.next(io).?);
    try testing.expectEqual(null, s.next(io));
    try testing.expect(!s.open(io));
}

test "only the first report counts, and reports for another connection are dropped" {
    const io = testing.io;
    var s: Settlements = .{};
    defer s.deinit(io, testing.allocator);
    try opened(&s, 1, &.{ 1, 2 });
    s.settle(io, 1, 1, .reject);
    s.settle(io, 1, 1, .ack);
    try testing.expectEqual(Action{ .reject = .{ .tag = 1, .requeue = false } }, s.next(io).?);
    s.settle(io, 1, 1, .ack);
    try testing.expectEqual(null, s.next(io));

    // Reconnected: tag 2 is another message now.
    try opened(&s, 2, &.{ 1, 2 });
    s.settle(io, 1, 2, .ack);
    try testing.expectEqual(null, s.next(io));
    s.settle(io, 2, 2, .ack);
    try testing.expectEqual(Action{ .ack = .{ .tag = 2, .multiple = false } }, s.next(io).?);
    try testing.expectError(error.DuplicateDeliveryTag, s.deliver(io, testing.allocator, 2, 2));
}

test "against a model of the broker: everything is settled once, as reported" {
    const io = testing.io;
    const a = testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x5e77);
    const random = prng.random();
    for (0..200) |_| {
        var s: Settlements = .{};
        defer s.deinit(io, a);
        const total = 300;
        // What each tag was reported as, and what the broker was told.
        var reported: [total + 1]?Outcome = @splat(null);
        var told: [total + 1]?Outcome = @splat(null);
        var delivered: u64 = 0;
        const prefetch = 1 + random.uintLessThan(u64, 40);
        while (true) {
            var unacked: u64 = 0;
            for (1..delivered + 1) |t| unacked += @intFromBool(told[t] == null);
            if (delivered == total and unacked == 0) break;
            if (delivered < total and unacked < prefetch and random.boolean()) {
                delivered += 1;
                try s.deliver(io, a, 7, delivered);
            }
            if (delivered > 0) {
                const tag = 1 + random.uintLessThan(u64, delivered);
                const outcome: Outcome = if (random.uintLessThan(u8, 10) == 0) random.enumValue(Outcome) else .ack;
                if (reported[tag] == null) reported[tag] = outcome;
                s.settle(io, 7, tag, outcome);
            }
            if (random.uintLessThan(u8, 4) == 0) while (s.next(io)) |action| switch (action) {
                .ack => |x| {
                    try testing.expectEqual(null, told[@intCast(x.tag)]);
                    const from: usize = if (x.multiple) 1 else @intCast(x.tag);
                    for (from..@intCast(x.tag + 1)) |t| {
                        if (told[t] == null) told[t] = .ack;
                    }
                },
                .reject => |x| {
                    try testing.expectEqual(null, told[@intCast(x.tag)]);
                    told[@intCast(x.tag)] = if (x.requeue) .requeue else .reject;
                },
            };
        }
        try testing.expectEqualSlices(?Outcome, reported[1..], told[1..]);
        try testing.expect(!s.open(io));
    }
}
