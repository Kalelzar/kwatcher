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

const schema = @import("kw-core").schema;

const Client = @import("client.zig");
const ChannelOpts = Client.ChannelOpts;
const BindOpts = Client.BindOpts;
const Response = Client.Response;

const LoggingClient = @This();

writer: *std.Io.Writer,
io: std.Io,

pub fn init(io: std.Io, writer: *std.Io.Writer) LoggingClient {
    return .{
        .io = io,
        .writer = writer,
    };
}

pub fn deinit(self: *LoggingClient) void {
    self.writer.flush() catch {};
}

pub fn client(self: *LoggingClient) Client {
    return .{
        .vtable = &.{
            .connect = connect,
            .disconnect = disconnect,
            .openChannel = openChannel,
            .closeChannel = closeChannel,
            .consume = consume,
            .getReturns = getReturns,
            .publish = publish,
            .reset = reset,
            .declareEphemeralQueue = declareEphemeralQueue,
            .declareDurableQueue = declareDurableQueue,
            .bind = bind,
            .unbind = unbind,
            .ack = ack,
            .reject = reject,
            .id = getId,
        },
        .ptr = self,
    };
}

fn getSelf(ptr: *anyopaque) *LoggingClient {
    return @ptrCast(@alignCast(ptr));
}

/// Returns the internal id of the client.
/// NOTE: You are probably looking for @see{ClientRegistry.id} instead.
fn getId(ptr: *anyopaque) []const u8 {
    _ = ptr;
    return "logging_client";
}

pub fn connect(ptr: *anyopaque) anyerror!void {
    const self = getSelf(ptr);
    _ = try self.writer.write("connect()\n");
}

fn disconnect(ptr: *anyopaque) anyerror!void {
    const self = getSelf(ptr);
    _ = try self.writer.write("disconnect()\n");
}

fn openChannel(ptr: *anyopaque, name: []const u8) anyerror!void {
    const self = getSelf(ptr);
    _ = try self.writer.print("openChannel({s})\n", .{name});
}

fn closeChannel(ptr: *anyopaque, name: []const u8) anyerror!void {
    const self = getSelf(ptr);
    _ = try self.writer.print("closeChannel({s})\n", .{name});
}

fn declareEphemeralQueue(ptr: *anyopaque) anyerror![]const u8 {
    const self = getSelf(ptr);
    _ = try self.writer.write("declareEphemeralQueue()\n");
    return "ephemeral";
}

fn declareDurableQueue(ptr: *anyopaque, queue: []const u8) anyerror![]const u8 {
    const self = getSelf(ptr);
    _ = try self.writer.print("declareDurableQueue({s})\n", .{queue});
    return queue;
}

fn bind(
    ptr: *anyopaque,
    queue: ?[]const u8,
    route: []const u8,
    exchange: []const u8,
    opts: BindOpts,
) anyerror![]const u8 {
    const self = getSelf(ptr);
    _ = try self.writer.print(
        "bind({s}): queue({s}) exchange({s}) opts.channel({s})\n",
        .{
            route,
            queue orelse "ephemeral",
            exchange,
            opts.channel_name orelse "default",
        },
    );
    return "consumer_tag";
}

/// Unbinds a consumer from the broker.
fn unbind(
    ptr: *anyopaque,
    consumer_tag: []const u8,
    opts: ChannelOpts,
) anyerror!void {
    const self = getSelf(ptr);
    _ = try self.writer.print("unbind({s}): opts.channel({s})\n", .{
        consumer_tag,
        opts.channel_name orelse "default",
    });
}

/// This is a NOOP
fn consume(ptr: *anyopaque, timeout_ns: i64) anyerror!?Response {
    const self = getSelf(ptr);
    _ = try self.writer.print("consume({})\n", .{timeout_ns});
    if (timeout_ns > 0) self.io.sleep(.fromNanoseconds(@intCast(timeout_ns)), .awake) catch {};
    return null;
}

/// This is a NOOP
pub fn getReturns(ptr: *anyopaque, timeout_ns: i64) !?Client.ReturnedMessage {
    const self = getSelf(ptr);
    _ = try self.writer.print("returns({})\n", .{timeout_ns});
    if (timeout_ns > 0) self.io.sleep(.fromNanoseconds(@intCast(timeout_ns)), .awake) catch {};
    return null;
}

/// Publishes a new message with the given options.
fn publish(
    ptr: *anyopaque,
    message: schema.SendMessage,
    opts: ChannelOpts,
) anyerror!void {
    const self = getSelf(ptr);
    _ = try self.writer.print(
        "publish({s}): exchange({s}) reply_to({s}) correlation_id({s}) replay({}) expiration({}) norecord({}) content_type({s}) opts.channel({s})\n\t",
        .{
            message.options.routing_key,
            message.options.exchange,
            message.options.reply_to orelse "none",
            message.options.correlation_id orelse "default",
            message.options.replay,
            message.options.expiration orelse 0,
            message.options.norecord,
            message.options.content_type,
            opts.channel_name orelse "default",
        },
    );
    if (std.mem.startsWith(u8, message.body, "ZPCK")) {
        _ = try self.writer.print("<zpack {d} bytes>\n", .{message.body.len});
    } else {
        _ = try self.writer.print("{s}\n", .{message.body});
    }
}

/// This is a NOOP.
fn ack(
    ptr: *anyopaque,
    delivery_tag: u64,
    opts: ChannelOpts,
) anyerror!void {
    const self = getSelf(ptr);
    _ = self;
    _ = delivery_tag;
    _ = opts;
}
/// This is a NOOP.
fn reject(
    ptr: *anyopaque,
    delivery_tag: u64,
    requeue: bool,
    opts: ChannelOpts,
) anyerror!void {
    const self = getSelf(ptr);
    _ = self;
    _ = delivery_tag;
    _ = requeue;
    _ = opts;
}
/// Frees any non-essential internal buffers.
fn reset(ptr: *anyopaque) void {
    const self = getSelf(ptr);
    self.writer.flush() catch {};
}
