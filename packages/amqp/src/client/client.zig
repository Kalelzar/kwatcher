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

/// A dynamic dispatch wrapper for a message client that follows
/// AMQP 0.9.1 semantics and definitions
pub const Amqp = @import("amqp_client.zig");
pub const Logging = @import("logging_client.zig");
pub const DurableCache = @import("durable_cache_client.zig");
pub const CircuitBreaker = @import("circuit_breaker_client.zig");
pub const BreakerRegistry = @import("breaker_registry.zig");
/// How a pool gets its clients (`base_client.zig` picks the factory).
pub const factory = @import("factory.zig");
/// KWSPEC's test client (built with `-Dtest-client`).
pub const Test = @import("test_client.zig");

const std = @import("std");
const amqp = @import("zamqp");

const schema = @import("kw-core").schema;
const core = @import("kw-core");

/// Header carried by replayed publishes (see `schema.MessageOptions.replay`).
pub const replay_header = "x-kw-replay";

/// Header with the event name of the route that published the message.
pub const publisher_header = "x-publisher-key";

/// Header with the origin of the mount that published the message
/// (`factory.Mount.origin`).
pub const origin_header = "x-origin";

/// Where every rejected or expired message of an ephemeral queue goes. A
/// headers exchange: a queue bound without arguments gets all of them,
/// whatever its routing key says.
pub const grave = "kw.grave";

/// The client interface
const Client = @This();

/// Pointer to the concrete implementation
ptr: *anyopaque,

/// The vtable of the implementation
vtable: *const VTable,

/// Optional parameters for operations that can target a specific communication channel.
pub const ChannelOpts = struct {
    channel_name: ?[]const u8 = null,
    /// The binary `CorrelationID` of the event that caused the call, as
    /// opaque bytes of any width; borrowed for the call. Empty when the
    /// caller has none. Recording clients write it as the KWRC record's
    /// correlation id; it never goes to the broker.
    correlation: []const u8 = "",
    /// `ack` and `reject`: the connection the delivery came on
    /// (`MessageResponse.connection`). When the client has another one by
    /// now this does nothing: the broker has taken the delivery back, and
    /// the tag may be another message's.
    connection: ?u64 = null,
    /// `ack`: every open delivery up to this one as well.
    multiple: bool = false,
};

/// Optional parameters for bind operations.
pub const BindOpts = struct {
    channel_name: ?[]const u8 = null,
    /// Borrowed for the call; the client owns any retained copy.
    consumer_tag: ?[]const u8 = null,
    /// As `ChannelOpts.correlation`.
    correlation: []const u8 = "",
    /// Take only the messages which this client's mount published under the
    /// publisher key `route`, instead of all that the exchange has. Only for
    /// `grave`, whose dead letters are everyone's otherwise.
    own: bool = false,
};

/// Represents a consumed message.
pub const Response = union(enum) {
    incoming: MessageResponse,
    returned: ReturnedMessage,

    /// Deinitialize the message.
    pub fn deinit(self: *Response) void {
        switch (self.*) {
            inline else => |*e| e.deinit(),
        }
    }
};

pub const Properties = struct {
    correlation_id: ?[]const u8 = null,
    reply_to: ?[]const u8 = null,
    content_type: ?[]const u8 = null,
    headers: std.StringHashMapUnmanaged([]const u8) = .empty,

    /// The event properties of a received message. The correlation id is
    /// only taken when it is a CorrelationID (anything else, or none, is
    /// unset); the replay mark travels in a header so that it applies to
    /// any id.
    pub fn eventProperties(self: *const Properties) core.event.Properties {
        return .{
            .correlation_id = if (self.correlation_id) |text|
                core.event.CorrelationID.parse(text) orelse .unset
            else
                .unset,
            .replay = self.headers.contains(replay_header),
        };
    }

    pub fn deinit(self: *Properties, alloc: std.mem.Allocator) void {
        if (self.correlation_id) |*i| {
            alloc.free(i.*);
        }
        if (self.reply_to) |*i| {
            alloc.free(i.*);
        }
        if (self.content_type) |*i| {
            alloc.free(i.*);
        }

        var it = self.headers.iterator();
        while (it.next()) |entry| {
            alloc.free(entry.key_ptr.*);
            alloc.free(entry.value_ptr.*);
        }

        self.headers.clearAndFree(alloc);
    }
};

/// `props`' event properties, under `trace` when it is set.
fn admitted(props: *const Properties, trace: core.event.CorrelationID) core.event.Properties {
    var ep = props.eventProperties();
    if (!trace.isUnset()) ep.correlation_id = trace;
    return ep;
}

/// A live message
pub const MessageResponse = struct {
    /// The key that was used to route the message
    routing_key: []const u8,
    /// The exchange that routed the message to us
    exchange: []const u8,
    /// The tag of the consumer that read the message
    consumer_tag: []const u8,
    /// The delivery tag of the message
    delivery_tag: u64,
    /// A value that indicates that the message has been redelivered.
    redelivered: bool,
    /// The number of the connection it came on, which `delivery_tag` only
    /// means something to.
    connection: u64 = 0,
    /// The received message
    message: struct {
        /// Any additional properties attached to the message
        basic_properties: Properties,
        /// The raw string body of the message.
        body: []const u8,
    },

    // The allocator that own the response
    allocator: std.mem.Allocator,
    /// The trace the client received the message under, apart from its
    /// properties: a test client's is the KWRC record's correlation id.
    /// The real client has none (unset).
    trace: core.event.CorrelationID = .unset,

    /// The event properties the message is admitted with: its properties'
    /// (`Properties.eventProperties`), under `trace` when it has one.
    pub fn eventProperties(self: *const MessageResponse) core.event.Properties {
        return admitted(&self.message.basic_properties, self.trace);
    }

    /// Deinitialize the message.
    pub fn deinit(self: *MessageResponse) void {
        self.message.basic_properties.deinit(self.allocator);
        self.allocator.free(self.message.body);
        self.allocator.free(self.consumer_tag);
        self.allocator.free(self.routing_key);
        self.allocator.free(self.exchange);
    }
};

/// A returned message that couldn't be routed
pub const ReturnedMessage = struct {
    /// The key that was used to route the message
    routing_key: []const u8,
    /// The exchange that routed the message to us
    exchange: []const u8,
    message: struct {
        /// Any additional properties attached to the message
        basic_properties: Properties,
        /// The raw string body of the message.
        body: []const u8,
    },

    // The allocator that own the response
    allocator: std.mem.Allocator,
    /// As `MessageResponse.trace`.
    trace: core.event.CorrelationID = .unset,

    /// As `MessageResponse.eventProperties`.
    pub fn eventProperties(self: *const ReturnedMessage) core.event.Properties {
        return admitted(&self.message.basic_properties, self.trace);
    }

    /// Deinitialize the message.
    pub fn deinit(self: *ReturnedMessage) void {
        self.message.basic_properties.deinit(self.allocator);
        self.allocator.free(self.message.body);
        self.allocator.free(self.routing_key);
        self.allocator.free(self.exchange);
    }
};

/// A vtable for a client inteface
pub const VTable = struct {
    /// Returns the internal id of the client.
    /// NOTE: You are probably looking for @see{ClientRegistry.id} instead.
    id: *const fn (self_ptr: *anyopaque) []const u8,
    /// Attempt to connect to the configured broker with the client.
    /// Will fail on a client that is already connected.
    connect: *const fn (self_ptr: *anyopaque) anyerror!void,
    /// Disconnect from the broker.
    disconnect: *const fn (self_ptr: *anyopaque) anyerror!void,
    /// Open a new channel with the given name.
    openChannel: *const fn (self_ptr: *anyopaque, name: []const u8) anyerror!void,
    /// Close an open channel.
    closeChannel: *const fn (self_ptr: *anyopaque, name: []const u8) anyerror!void,
    /// Declare a new ephemeral queue.
    /// Returns the name of the newly generated queue.
    declareEphemeralQueue: *const fn (self_ptr: *anyopaque) anyerror![]const u8,
    /// Declare a new durable queue with the given name.
    /// Returns the name of the newly generated queue.
    declareDurableQueue: *const fn (self_ptr: *anyopaque, queue: []const u8) anyerror![]const u8,
    /// Binds a consumer with a routing key to a given queue over an exchange.
    /// Returns the consumer tag of the new binding.
    /// NOTE: The queue will be created if it doesn't exist (as a durable queue)
    /// Passing null to queue will create a new ephemeral queue instead.
    bind: *const fn (
        self_ptr: *anyopaque,
        queue: ?[]const u8,
        route: []const u8,
        exchange: []const u8,
        opts: BindOpts,
    ) anyerror![]const u8,
    /// Unbinds a consumer from the broker.
    unbind: *const fn (
        self_ptr: *anyopaque,
        consumer_tag: []const u8,
        opts: ChannelOpts,
    ) anyerror!void,
    /// Attempts a non-blocking read of a message that will wait for the given timeout in ns.
    /// Will return null if no message is available.
    consume: *const fn (self_ptr: *anyopaque, timeout_ns: i64) anyerror!?Response,
    /// Attempts a non-blocking read of a returned message that will wait for the given timeout in ns.
    /// Will return null if no returned message is available.
    getReturns: *const fn (self_ptr: *anyopaque, timeout_ns: i64) anyerror!?ReturnedMessage,
    /// Publishes a new message with the given options.
    publish: *const fn (
        self_ptr: *anyopaque,
        message: schema.SendMessage,
        opts: ChannelOpts,
    ) anyerror!void,
    /// Acknowledges a message with the given tag.
    ack: *const fn (
        self_ptr: *anyopaque,
        delivery_tag: u64,
        opts: ChannelOpts,
    ) anyerror!void,
    /// Rejects a message with the given tag, optionally requeuing it.
    reject: *const fn (
        self_ptr: *anyopaque,
        delivery_tag: u64,
        requeue: bool,
        opts: ChannelOpts,
    ) anyerror!void,
    /// Frees any non-essential internal buffers.
    reset: *const fn (self_ptr: *anyopaque) void,
    /// The number of the live connection: no two in a process share one.
    /// Null without a connection, and for a client that has none to number.
    connection: *const fn (self_ptr: *anyopaque) ?u64 = noConnection,

    fn noConnection(_: *anyopaque) ?u64 {
        return null;
    }
};

/// Returns the internal id of the client.
/// NOTE: You are probably looking for @see{ClientRegistry.id} instead.
pub fn id(self: Client) []const u8 {
    return self.vtable.id(self.ptr);
}

/// Attempt to connect to the configured broker with the client.
/// Whether reconnecting while already connected is an error
/// is decided by the backend.
pub fn connect(self: Client) !void {
    return self.vtable.connect(self.ptr);
}

/// Disconnect from the broker.
pub fn disconnect(self: Client) !void {
    return self.vtable.disconnect(self.ptr);
}

/// Open a new channel with the given name.
pub fn openChannel(self: Client, name: []const u8) !void {
    return self.vtable.openChannel(self.ptr, name);
}

/// Close an open channel.
pub fn closeChannel(self: Client, name: []const u8) !void {
    return self.vtable.closeChannel(self.ptr, name);
}

/// Declare a new ephemeral queue.
/// Returns the name of the newly generated queue.
pub fn declareEphemeralQueue(self: Client) ![]const u8 {
    return self.vtable.declareEphemeralQueue(self.ptr);
}

/// Declare a new durable queue with the given name.
/// Returns the name of the newly generated queue.
pub fn declareDurableQueue(self: Client, queue: []const u8) ![]const u8 {
    return self.vtable.declareDurableQueue(self.ptr, queue);
}

/// Binds a consumer with a routing key to a given queue over an exchange.
/// Returns the consumer tag of the new binding.
/// NOTE: The queue will be created if it doesn't exist (as a durable queue)
/// Passing null to queue will create a new ephemeral queue instead.
pub fn bind(
    self: Client,
    queue: ?[]const u8,
    route: []const u8,
    exchange: []const u8,
    opts: BindOpts,
) ![]const u8 {
    return self.vtable.bind(self.ptr, queue, route, exchange, opts);
}

/// Unbinds a consumer from the broker.
pub fn unbind(
    self: Client,
    consumer_tag: []const u8,
    opts: ChannelOpts,
) !void {
    return self.vtable.unbind(self.ptr, consumer_tag, opts);
}

/// Attempts a non-blocking read of a message that will wait for the given timeout in ns.
/// Will return null if no message is available.
pub fn consume(self: Client, timeout_ns: i64) !?Response {
    return self.vtable.consume(self.ptr, timeout_ns);
}

/// Attempts a non-blocking read of a message that will wait for the given timeout in ns.
/// Will return null if no message is available.
pub fn getReturns(self: Client, timeout_ns: i64) !?ReturnedMessage {
    return self.vtable.getReturns(self.ptr, timeout_ns);
}

/// Publishes a new message with the given options.
pub fn publish(
    self: Client,
    message: schema.SendMessage,
    opts: ChannelOpts,
) !void {
    return self.vtable.publish(self.ptr, message, opts);
}

/// Acknowledges a message with the given tag.
pub fn ack(
    self: Client,
    delivery_tag: u64,
    opts: ChannelOpts,
) !void {
    return self.vtable.ack(self.ptr, delivery_tag, opts);
}

/// Rejects a message with the given tag, optionally requeuing it.
pub fn reject(
    self: Client,
    delivery_tag: u64,
    requeue: bool,
    opts: ChannelOpts,
) !void {
    return self.vtable.reject(self.ptr, delivery_tag, requeue, opts);
}

/// Frees any non-essential internal buffers.
pub fn reset(self: Client) void {
    self.vtable.reset(self.ptr);
}

/// The number of the live connection: no two in a process share one.
/// A client reconnects by itself, but its consumers are gone then: whoever
/// bound them has to notice that this changed and bind them again.
pub fn connection(self: Client) ?u64 {
    return self.vtable.connection(self.ptr);
}

test "eventProperties flags a replay whatever the correlation id is" {
    const a = std.testing.allocator;
    var props: Properties = .{};
    defer props.deinit(a);

    // Live message with an id from elsewhere: unset, not a replay.
    props.correlation_id = try a.dupe(u8, "cafebabe");
    try std.testing.expect(props.eventProperties().correlation_id.isUnset());
    try std.testing.expect(!props.eventProperties().replay);

    try props.headers.put(a, try a.dupe(u8, replay_header), try a.dupe(u8, "1"));

    // Replayed: the foreign id still yields a replay-marked event.
    try std.testing.expect(props.eventProperties().correlation_id.isUnset());
    try std.testing.expect(props.eventProperties().replay);

    // Replayed with no id at all.
    a.free(props.correlation_id.?);
    props.correlation_id = null;
    try std.testing.expect(props.eventProperties().replay);

    // Replayed CorrelationID: parsed as recorded, still flagged.
    const root = core.event.CorrelationID.newSyntheticRoot(std.testing.io, 1, 2);
    props.correlation_id = try std.fmt.allocPrint(a, "{f}", .{root});
    try std.testing.expectEqual(root, props.eventProperties().correlation_id);
    try std.testing.expect(props.eventProperties().replay);
}
