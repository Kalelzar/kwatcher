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

//! The way from the client application to the broker, which can be cut.
//!
//! kw-amqp talks to a broker in C, and nothing interrupts a call of that: one to
//! a broker that says nothing lasts until rabbitmq-c gives up, 12 s for a login
//! and without end for most others, and an application that stops still makes
//! some 30 of them. So the application is given an address on loopback, and what
//! it sends there goes on to the broker as it is. Once that way is cut, each
//! call in progress and each later one fails at once, and the application ends
//! by itself.

const std = @import("std");
const net = std.Io.net;

pub const Relay = struct {
    /// As `Lookup` needs it.
    gpa: std.mem.Allocator,
    io: std.Io,
    /// The broker's.
    host: []const u8,
    port: i32,
    listener: net.Server,
    accepting: std.Io.Future(void),
    /// Of `is_cut`, and of what is added to `carrying`.
    lock: std.Io.Mutex = .init,
    is_cut: bool = false,
    carrying: std.Io.Group = .init,

    pub fn start(relay: *Relay, gpa: std.mem.Allocator, io: std.Io, host: []const u8, port: i32) !void {
        const any: net.IpAddress = .{ .ip4 = .loopback(0) };
        relay.* = .{ .gpa = gpa, .io = io, .host = host, .port = port, .listener = try any.listen(io, .{}), .accepting = undefined };
        errdefer relay.listener.deinit(io);
        relay.accepting = try io.concurrent(accept, .{relay});
    }

    /// The port on 127.0.0.1 that stands for the broker.
    pub fn localPort(relay: *const Relay) u16 {
        return relay.listener.socket.address.getPort();
    }

    /// Ends each connection, and from now on each new one as soon as it is made.
    pub fn cut(relay: *Relay) void {
        {
            relay.lock.lockUncancelable(relay.io);
            defer relay.lock.unlock(relay.io);
            relay.is_cut = true;
        }
        relay.carrying.cancel(relay.io);
    }

    pub fn stop(relay: *Relay) void {
        relay.cut();
        relay.accepting.cancel(relay.io);
        relay.listener.deinit(relay.io);
    }

    fn accept(relay: *Relay) void {
        const io = relay.io;
        while (true) {
            const client = relay.listener.accept(io) catch |err| switch (err) {
                error.Canceled => return,
                // One that is gone already, or no room for it now.
                else => {
                    io.sleep(.fromMilliseconds(10), .awake) catch return;
                    continue;
                },
            };
            relay.lock.lockUncancelable(io);
            defer relay.lock.unlock(io);
            if (relay.is_cut) client.close(io) else relay.carrying.concurrent(io, carry, .{ relay, client }) catch client.close(io);
        }
    }

    fn carry(relay: *Relay, client: net.Stream) void {
        const io = relay.io;
        defer client.close(io);
        const broker = relay.connect() catch |err| {
            if (err != error.Canceled) std.log.warn("kw-spec-secret: the broker {s}:{d} is not reached: {t}", .{ relay.host, relay.port, err });
            return;
        };
        defer broker.close(io);
        var over: std.Io.Event = .unset;
        var there = io.concurrent(pass, .{ io, client, broker, &over }) catch return;
        defer there.cancel(io);
        var back = io.concurrent(pass, .{ io, broker, client, &over }) catch return;
        defer back.cancel(io);
        over.wait(io) catch {};
    }

    fn connect(relay: *Relay) !net.Stream {
        const port = std.math.cast(u16, relay.port) orelse return error.InvalidPort;
        if (net.IpAddress.parse(relay.host, port)) |address| return address.connect(relay.io, .{ .mode = .stream }) else |_| {}
        const lookup = try Lookup.start(relay.gpa, relay.host, port);
        defer lookup.leave();
        try lookup.done.wait(relay.io);
        try lookup.result;
        var last: anyerror = error.UnknownHostName;
        while (lookup.found.getOneUncancelable(relay.io)) |found| switch (found) {
            .canonical_name => {},
            .address => |address| return address.connect(relay.io, .{ .mode = .stream }) catch |err| {
                if (err == error.Canceled) return err;
                last = err;
                continue;
            },
        } else |_| return last;
    }
};

/// Passes on what `from` says, until one of the two ends; sets `over` then.
fn pass(io: std.Io, from: net.Stream, to: net.Stream, over: *std.Io.Event) void {
    defer over.set(io);
    var buf: [16 << 10]u8 = undefined;
    var reader = from.reader(io, &buf);
    var writer = to.writer(io, &.{});
    while (true) {
        reader.interface.fillMore() catch return;
        writer.interface.writeAll(reader.interface.buffered()) catch return;
        reader.interface.tossBuffered();
    }
}

/// The lookup of a host's addresses, on a thread that is not waited for: glibc's
/// cannot be interrupted, and lasts long where no name server answers. So `gpa`
/// has to be thread-safe, and to be there for as long as the process is.
pub const Lookup = struct {
    gpa: std.mem.Allocator,
    name: [net.HostName.max_len]u8,
    len: usize,
    port: u16,
    /// Room for 16 at least is what keeps `lookup` from waiting for it.
    buffer: [32]net.HostName.LookupResult,
    found: std.Io.Queue(net.HostName.LookupResult),
    result: net.HostName.LookupError!void,
    done: std.Io.Event,
    /// The thread, and who started it: the last to leave frees this.
    users: std.atomic.Value(u8),

    pub fn start(gpa: std.mem.Allocator, host: []const u8, port: u16) !*Lookup {
        const name: net.HostName = try .init(host);
        const lookup = try gpa.create(Lookup);
        errdefer gpa.destroy(lookup);
        lookup.* = .{ .gpa = gpa, .name = undefined, .len = name.bytes.len, .port = port, .buffer = undefined, .found = .init(&lookup.buffer), .result = {}, .done = .unset, .users = .init(2) };
        @memcpy(lookup.name[0..name.bytes.len], name.bytes);
        const thread = try std.Thread.spawn(.{}, run, .{lookup});
        thread.detach();
        return lookup;
    }

    fn run(lookup: *Lookup) void {
        // The caller's may be gone before this is.
        const io = std.Io.Threaded.global_single_threaded.io();
        const name: net.HostName = .{ .bytes = lookup.name[0..lookup.len] };
        lookup.result = resolve(name, io, &lookup.found, .{ .port = lookup.port });
        lookup.done.set(io);
        lookup.leave();
    }

    pub fn leave(lookup: *Lookup) void {
        if (lookup.users.fetchSub(1, .acq_rel) == 1) lookup.gpa.destroy(lookup);
    }

    /// What looks a name up; a test has its own.
    pub var resolve: *const fn (net.HostName, std.Io, *std.Io.Queue(net.HostName.LookupResult), net.HostName.LookupOptions) net.HostName.LookupError!void = net.HostName.lookup;
};

/// `io`, but that looking a name up is a `Lookup`, so that what connects to one
/// ends as soon as it is canceled. For connections: they ask for the addresses
/// of each family, and not for the canonical name. `vtable` is the result's.
pub fn withLookups(io: std.Io, vtable: *std.Io.VTable) std.Io {
    vtable.* = io.vtable.*;
    vtable.netLookup = netLookup;
    return .{ .userdata = io.userdata, .vtable = vtable };
}

fn netLookup(_: ?*anyopaque, name: net.HostName, resolved: *std.Io.Queue(net.HostName.LookupResult), options: net.HostName.LookupOptions) net.HostName.LookupError!void {
    // Which `Threaded` it is does not matter: a wait is the thread's, and is
    // canceled with the task there.
    const io = std.Io.Threaded.global_single_threaded.io();
    defer resolved.close(io);
    const lookup = Lookup.start(std.heap.smp_allocator, name.bytes, options.port) catch return error.SystemResources;
    defer lookup.leave();
    try lookup.done.wait(io);
    try lookup.result;
    while (lookup.found.getOneUncancelable(io)) |found| {
        resolved.putOne(io, found) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.Closed => unreachable, // Not before this returns.
        };
    } else |_| {}
}

// ---------------------------------------------------------------------------

const testing = std.testing;

/// A broker of the tests: says "hello", and then what it hears; or takes
/// connections and says nothing.
const Peer = struct {
    listener: net.Server,
    says: bool,

    fn run(peer: *Peer) void {
        const io = testing.io;
        const conn = peer.listener.accept(io) catch return;
        defer conn.close(io);
        var over: std.Io.Event = .unset;
        if (!peer.says) return over.wait(io) catch {};
        var writer = conn.writer(io, &.{});
        writer.interface.writeAll("hello") catch return;
        pass(io, conn, conn, &over);
    }
};

test "a relay passes on both ways, and once it is cut each connection ends at once" {
    const io = testing.io;
    const any: net.IpAddress = .{ .ip4 = .loopback(0) };
    // By its address, and by a name that is looked up.
    for ([_][]const u8{ "127.0.0.1", "localhost" }) |host| for ([_]bool{ true, false }) |says| {
        var peer: Peer = .{ .listener = try any.listen(io, .{}), .says = says };
        defer peer.listener.deinit(io);
        var serving = try io.concurrent(Peer.run, .{&peer});
        defer serving.cancel(io);
        var relay: Relay = undefined;
        // Not the testing allocator: a lookup's thread may be the last to leave.
        try relay.start(std.heap.smp_allocator, io, host, peer.listener.socket.address.getPort());
        defer relay.stop();
        const local: net.IpAddress = .{ .ip4 = .loopback(relay.localPort()) };

        const client = try local.connect(io, .{ .mode = .stream });
        defer client.close(io);
        var buf: [64]u8 = undefined;
        var reader = client.reader(io, &buf);
        if (says) {
            try testing.expectEqualStrings("hello", try reader.interface.take(5));
            var writer = client.writer(io, &.{});
            try writer.interface.writeAll("and back");
            try testing.expectEqualStrings("and back", try reader.interface.take(8));
        }
        const before = std.Io.Timestamp.now(io, .awake);
        relay.cut();
        if (reader.interface.takeByte()) |_| return error.TestExpectedError else |_| {}
        for (0..3) |_| {
            const late = try local.connect(io, .{ .mode = .stream });
            defer late.close(io);
            var late_reader = late.reader(io, &buf);
            if (late_reader.interface.takeByte()) |_| return error.TestExpectedError else |_| {}
        }
        try testing.expect(before.durationTo(.now(io, .awake)).toMilliseconds() < 2000);
    };
}

test "a broker that is not reached ends the connection to it" {
    const io = testing.io;
    for ([_]struct { []const u8, i32 }{ .{ "127.0.0.1", 1 }, .{ "127.0.0.1", 70_000 }, .{ "not a host", 1 } }) |broker| {
        var relay: Relay = undefined;
        try relay.start(std.heap.smp_allocator, io, broker[0], broker[1]);
        defer relay.stop();
        const local: net.IpAddress = .{ .ip4 = .loopback(relay.localPort()) };
        const client = try local.connect(io, .{ .mode = .stream });
        defer client.close(io);
        var buf: [1]u8 = undefined;
        var reader = client.reader(io, &buf);
        if (reader.interface.takeByte()) |_| return error.TestExpectedError else |_| {}
    }
}
