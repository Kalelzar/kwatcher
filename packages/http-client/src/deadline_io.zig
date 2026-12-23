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

//! Another Io whose stream reads (`net_read`) end at a deadline; everything
//! else goes to that Io unchanged. It puts a limit on reads made by code that
//! takes an Io but no timeout, as std's TLS handshake does. The calling
//! thread does the waiting: no task is started, so an Io that has none to
//! spare can still enforce the deadline.

const std = @import("std");
const builtin = @import("builtin");

const DeadlineIo = @This();

inner: std.Io,
deadline: std.Io.Clock.Timestamp,
/// Set once a read was given up: its caller only sees a failed connection.
failure: ?(std.Io.Timeout.Error || std.Io.ConcurrentError) = null,

/// Valid while `self` is, and for one reading task at a time.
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
    if (operation != .net_read) return self.inner.operate(operation);
    return self.read(operation) catch |err| switch (err) {
        error.Canceled => |e| return e,
        error.Unexpected => |e| .{ .net_read = e },
        error.Timeout, error.ConcurrencyUnavailable => |e| {
            self.failure = e;
            return .{ .net_read = error.ConnectionTimedOut };
        },
    };
}

fn read(self: *DeadlineIo, operation: std.Io.Operation) (std.Io.Batch.AwaitConcurrentError || std.Io.UnexpectedError)!std.Io.Operation.Result {
    // Also when there is something to read: a peer that never stops sending
    // must not outlast the deadline.
    if (self.remaining() <= 0) return error.Timeout;
    if (builtin.os.tag == .windows) {
        // std has no timeout for socket reads here (Io.Threaded, 0.17.1).
        while (!try pollWindows(self.inner, operation.net_read.socket_handle, self.remaining())) {
            if (self.remaining() <= 0) return error.Timeout;
        }
        return self.inner.operate(operation);
    }
    // Not `operateTimeout`: it leaves the read pending when it times out.
    var storage: [1]std.Io.Operation.Storage = undefined;
    var batch: std.Io.Batch = .init(&storage);
    defer batch.cancel(self.inner);
    batch.addAt(0, operation);
    try batch.awaitConcurrent(self.inner, .{ .deadline = self.deadline });
    return batch.next().?.result;
}

fn remaining(self: *const DeadlineIo) i96 {
    return self.deadline.durationFromNow(self.inner).raw.nanoseconds;
}

/// Waits until the socket can be read without blocking (data, the peer's
/// close or a failure) and returns true, or returns false after `ns`, or
/// sooner. This is what winsock's `select` does: the driver keeps the time.
fn pollWindows(on: std.Io, socket: std.Io.net.Socket.Handle, ns: i96) (std.Io.Cancelable || std.Io.UnexpectedError)!bool {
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
    // AFD_POLL_RECEIVE, _DISCONNECT, _ABORT and _LOCAL_CLOSE.
    const readable = 0x01 | 0x08 | 0x10 | 0x20;
    // Never 0, which would complete at once; an operation has to be pending
    // for `operate` to wait for it. A minute keeps any deadline in range.
    const ticks = std.math.clamp(@divFloor(ns, 100), 1, std.time.ns_per_min / 100);
    var info: PollInfo = .{ .timeout = -@as(i64, @intCast(ticks)), .handle = socket, .events = readable };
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
