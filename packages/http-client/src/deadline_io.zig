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

//! Another Io whose stream reads and writes (`net_read`, `net_write`) end at
//! a deadline; everything else goes to that Io unchanged. It puts a limit on
//! code that takes an Io but no timeout, as std's TLS handshake does. The
//! calling thread does the waiting: no task is started, so an Io that has
//! none to spare can still enforce the deadline.

const std = @import("std");
const builtin = @import("builtin");

const DeadlineIo = @This();

inner: std.Io,
deadline: std.Io.Clock.Timestamp,
/// Set once a read or write was given up: its caller only sees a failed
/// connection.
failure: ?(std.Io.Timeout.Error || std.Io.ConcurrentError) = null,

/// Valid while `self` is, and for one task at a time.
pub fn io(self: *DeadlineIo) std.Io {
    return .{ .userdata = self, .vtable = &vtable };
}

const vtable: std.Io.VTable = table: {
    var table: std.Io.VTable = undefined;
    for (std.meta.fieldNames(std.Io.VTable)) |name| @field(table, name) = forward(name);
    table.operate = operate;
    break :table table;
};

/// The function `name` of the inner Io, called with that Io's userdata.
fn forward(comptime name: []const u8) @FieldType(std.Io.VTable, name) {
    const info = @typeInfo(@typeInfo(@FieldType(std.Io.VTable, name)).pointer.child).@"fn";
    const P = info.param_types;
    const R = info.return_type.?;
    return switch (P.len) {
        1 => &struct {
            fn call(u: ?*anyopaque) R {
                const to = fromUserdata(u).inner;
                return @field(to.vtable, name)(to.userdata);
            }
        }.call,
        2 => &struct {
            fn call(u: ?*anyopaque, a: P[1].?) R {
                const to = fromUserdata(u).inner;
                return @field(to.vtable, name)(to.userdata, a);
            }
        }.call,
        3 => &struct {
            fn call(u: ?*anyopaque, a: P[1].?, b: P[2].?) R {
                const to = fromUserdata(u).inner;
                return @field(to.vtable, name)(to.userdata, a, b);
            }
        }.call,
        4 => &struct {
            fn call(u: ?*anyopaque, a: P[1].?, b: P[2].?, c: P[3].?) R {
                const to = fromUserdata(u).inner;
                return @field(to.vtable, name)(to.userdata, a, b, c);
            }
        }.call,
        5 => &struct {
            fn call(u: ?*anyopaque, a: P[1].?, b: P[2].?, c: P[3].?, d: P[4].?) R {
                const to = fromUserdata(u).inner;
                return @field(to.vtable, name)(to.userdata, a, b, c, d);
            }
        }.call,
        6 => &struct {
            fn call(u: ?*anyopaque, a: P[1].?, b: P[2].?, c: P[3].?, d: P[4].?, e: P[5].?) R {
                const to = fromUserdata(u).inner;
                return @field(to.vtable, name)(to.userdata, a, b, c, d, e);
            }
        }.call,
        else => @compileError("std.Io.VTable." ++ name ++ ": add an arm for its number of parameters"),
    };
}

fn fromUserdata(userdata: ?*anyopaque) *DeadlineIo {
    return @ptrCast(@alignCast(userdata));
}

fn operate(userdata: ?*anyopaque, operation: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
    const self = fromUserdata(userdata);
    const result = switch (operation) {
        .net_read => self.perform(operation),
        .net_write => |write| self.performWrite(write),
        else => return self.inner.operate(operation),
    };
    return result catch |err| switch (err) {
        error.Canceled => |e| return e,
        error.Unexpected => |e| failed(operation, e),
        error.Timeout, error.ConcurrencyUnavailable => |e| {
            self.failure = e;
            return failed(operation, error.ConnectionTimedOut);
        },
    };
}

fn failed(operation: std.Io.Operation, err: error{ ConnectionTimedOut, Unexpected }) std.Io.Operation.Result {
    return if (operation == .net_read) .{ .net_read = err } else .{ .net_write = err };
}

const Error = std.Io.Batch.AwaitConcurrentError || std.Io.UnexpectedError;

/// Waits until the socket is ready for `operation`, then does it.
fn perform(self: *DeadlineIo, operation: std.Io.Operation) Error!std.Io.Operation.Result {
    // Also when the socket is ready: a peer that never stops sending must
    // not outlast the deadline.
    if (self.remaining() <= 0) return error.Timeout;
    if (builtin.os.tag == .windows) {
        // std has no timeout for socket I/O here (Io.Threaded, 0.17.1).
        const socket, const events: std.os.windows.ULONG = switch (operation) {
            .net_read => |o| .{ o.socket_handle, poll_readable },
            .net_write => |o| .{ o.socket_handle, poll_writable },
            else => unreachable,
        };
        while (!try pollWindows(self.inner, socket, events, self.remaining())) {
            if (self.remaining() <= 0) return error.Timeout;
        }
        return self.inner.operate(operation);
    }
    // Not `operateTimeout`: it leaves the operation pending when it times out.
    var storage: [1]std.Io.Operation.Storage = undefined;
    var batch: std.Io.Batch = .init(&storage);
    defer batch.cancel(self.inner);
    batch.addAt(0, operation);
    try batch.awaitConcurrent(self.inner, .{ .deadline = self.deadline });
    return batch.next().?.result;
}

fn performWrite(self: *DeadlineIo, write: std.Io.Operation.NetWrite) Error!std.Io.Operation.Result {
    // A writable socket takes a write of any size at once here.
    if (builtin.os.tag == .windows) return self.perform(.{ .net_write = write });
    // Elsewhere it may have room for only part of it, and std's write would
    // block until the rest fits. So std only waits, with an empty write, and
    // what fits is sent here. A short write is fine: the caller sends the rest.
    const posix = std.posix;
    const data = write.data[0 .. write.data.len - @intFromBool(write.splat == 0)];
    const bytes = if (write.header.len != 0) write.header else for (data) |bytes| {
        if (bytes.len != 0) break bytes;
    } else return self.perform(.{ .net_write = write });
    const iov: [1]posix.iovec_const = .{.{ .base = bytes.ptr, .len = bytes.len }};
    const msg: posix.msghdr_const = .{
        .name = null,
        .namelen = 0,
        .iov = &iov,
        .iovlen = 1,
        .control = if (write.control.len == 0) null else @constCast(write.control.ptr),
        .controllen = @intCast(write.control.len),
        .flags = 0,
    };
    while (true) {
        const ready = try self.perform(.{ .net_write = .{ .socket_handle = write.socket_handle, .data = &.{""} } });
        _ = ready.net_write catch return ready;
        const rc = posix.system.sendmsg(write.socket_handle, &msg, posix.MSG.DONTWAIT | posix.MSG.NOSIGNAL);
        switch (posix.errno(rc)) {
            .SUCCESS => return .{ .net_write = @intCast(rc) },
            .AGAIN, .INTR => {},
            .CONNRESET, .PIPE => return .{ .net_write = error.ConnectionResetByPeer },
            else => |err| return posix.unexpectedErrno(err),
        }
    }
}

fn remaining(self: *const DeadlineIo) i96 {
    return self.deadline.durationFromNow(self.inner).raw.nanoseconds;
}

/// AFD_POLL_ABORT and _LOCAL_CLOSE: the operation would fail at once.
const poll_failed = 0x10 | 0x20;
/// AFD_POLL_RECEIVE and _DISCONNECT (the peer's close).
const poll_readable = 0x01 | 0x08 | poll_failed;
/// AFD_POLL_SEND.
const poll_writable = 0x04 | poll_failed;

/// Waits until one of `events` holds for the socket and returns true, or
/// returns false after `ns`, or sooner. This is what winsock's `select`
/// does: the driver keeps the time.
fn pollWindows(on: std.Io, socket: std.Io.net.Socket.Handle, events: std.os.windows.ULONG, ns: i96) (std.Io.Cancelable || std.Io.UnexpectedError)!bool {
    const windows = std.os.windows;
    // AFD_POLL_INFO, with one AFD_POLL_HANDLE_INFO.
    const PollInfo = extern struct {
        /// Units of 100 ns; negative is from now.
        timeout: windows.LARGE_INTEGER,
        handle_count: windows.ULONG = 1,
        exclusive: windows.ULONG = 0,
        handle: windows.HANDLE,
        events: windows.ULONG,
        status: windows.NTSTATUS = .SUCCESS,
    };
    // Never 0, which would complete at once; an operation has to be pending
    // for `operate` to wait for it. A minute keeps any deadline in range.
    const ticks = std.math.clamp(@divFloor(ns, 100), 1, std.time.ns_per_min / 100);
    var info: PollInfo = .{ .timeout = -@as(i64, @intCast(ticks)), .handle = socket, .events = events };
    const result = try on.operate(.{ .device_io_control = .{
        .file = .{ .handle = socket, .flags = .{ .nonblocking = true } },
        .code = windows.IOCTL.AFD.POLL,
        .in = @ptrCast(&info),
        .out = @ptrCast(&info),
    } });
    return switch (result.device_io_control.u.Status) {
        .SUCCESS => info.handle_count != 0,
        .TIMEOUT => false,
        else => |status| windows.unexpectedStatus(status),
    };
}

test "writes end at the deadline when the peer doesn't read, and lose nothing when it reads late" {
    const t = std.testing;
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);

    // More than the sockets' buffers hold, so POSIX can't take it in one
    // write. Windows can, but then takes no second one: it is sent twice.
    const bytes = try t.allocator.alloc(u8, 32 << 20);
    defer t.allocator.free(bytes);
    for (bytes, 0..) |*byte, i| byte.* = @truncate(i ^ (i >> 8) ^ (i >> 16));

    const Side = struct {
        fn write(io_: std.Io, conn: std.Io.net.Stream, all: []const u8, done: *std.Io.Event) !void {
            defer done.set(t.io);
            var writer = conn.writer(io_, &.{});
            for (0..2) |_| try writer.interface.writeAll(all);
        }

        fn readLate(conn: std.Io.net.Stream, expected: []const u8) !void {
            try t.io.sleep(.fromMilliseconds(200), .awake);
            var buf: [64 << 10]u8 = undefined;
            var reader = conn.reader(t.io, &.{});
            for (0..2) |_| {
                var rest = expected;
                while (rest.len != 0) : (rest = rest[buf.len..]) {
                    try reader.interface.readSliceAll(&buf);
                    try t.expectEqualSlices(u8, rest[0..buf.len], &buf);
                }
            }
        }
    };

    for ([_]bool{ false, true }) |reads| {
        const conn = try listener.socket.address.connect(t.io, .{ .mode = .stream });
        defer conn.close(t.io);
        const peer = try listener.accept(t.io);
        defer peer.close(t.io);
        var limited: DeadlineIo = .{
            .inner = t.io,
            .deadline = .fromNow(t.io, .{ .raw = .fromMilliseconds(if (reads) 30_000 else 300), .clock = .awake }),
        };
        var done: std.Io.Event = .unset;
        var writing = try t.io.concurrent(Side.write, .{ limited.io(), conn, bytes, &done });
        defer writing.cancel(t.io) catch {};
        if (reads) {
            try Side.readLate(peer, bytes);
            try writing.await(t.io);
        } else {
            try done.waitTimeout(t.io, .{ .duration = .{ .raw = .fromMilliseconds(5_000), .clock = .awake } });
            try t.expectError(error.WriteFailed, writing.await(t.io));
            try t.expectEqual(error.Timeout, limited.failure.?);
        }
    }
}
