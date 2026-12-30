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
const log = std.log.scoped(.amqp_client);

const amqp = @import("zamqp");

const schema = @import("kw-core").schema;
const config = @import("kw-core").config;

const Client = @import("client.zig");
const factory = @import("factory.zig");

/// A client for receiving and sending messages over the Advanced Message Queue Protocol (0_9_1)
const AmqpClient = @This();
const metric = @import("../driver_metrics.zig");

const grave = Client.grave;

/// Errors related to state.
pub const StateError = error{ InvalidState, StateCorrupted };

/// Errors related to authorization
pub const AuthError = error{AuthFailed};

/// Errors related to memory and allocations.
pub const MemError = std.mem.Allocator.Error;

/// Errors related to AMQP
pub const AmqpError = amqp.Error;

/// The possible states of the client
pub const State = enum {
    connected, //< A client that is connected
    disconnected, //< A client that isn't connected.
    invalid, //< A client in an invalid state.
};

const Channel = struct {
    const Binding = struct {
        queue: []const u8,
        route: []const u8,
        exchange: []const u8,
        /// See `Client.BindOpts.own`.
        own: bool,

        /// Copies: a queue name the broker made up is in a buffer that
        /// `reset` recycles, and a route may be a template's old value.
        fn init(allocator: std.mem.Allocator, queue: []const u8, route: []const u8, exchange: []const u8, own: bool) MemError!Binding {
            const own_queue = try allocator.dupe(u8, queue);
            errdefer allocator.free(own_queue);
            const own_route = try allocator.dupe(u8, route);
            errdefer allocator.free(own_route);
            return .{ .queue = own_queue, .route = own_route, .exchange = try allocator.dupe(u8, exchange), .own = own };
        }

        fn deinit(self: Binding, allocator: std.mem.Allocator) void {
            allocator.free(self.queue);
            allocator.free(self.route);
            allocator.free(self.exchange);
        }
    };

    this: amqp.Channel,
    /// Maps a consumer tag to the relevant binding.
    bindings: std.StringHashMapUnmanaged(Binding),

    pub fn init(ch: amqp.Channel) Channel {
        return .{
            .this = ch,
            .bindings = .empty,
        };
    }

    pub fn deinit(self: *Channel, allocator: std.mem.Allocator) void {
        var it = self.bindings.iterator();
        while (it.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            entry.value_ptr.deinit(allocator);
        }
        self.bindings.deinit(allocator);
    }
};

/// The number of the last connection made by any client.
var last_connection: std.atomic.Value(u64) = .init(0);

/// Data related to the active connection.
const Connection = struct {
    this: amqp.Connection,
    /// See `Client.connection`.
    number: u64,
    allocator: std.mem.Allocator,
    socket: amqp.TcpSocket,
    channels: std.StringHashMapUnmanaged(Channel),
    counter: u16 = 1,
    /// The client's; outlives the connection.
    origin: []const u8 = "",
    metrics: if (metric.enabled) ?*metric.State else void = if (metric.enabled) null else {},

    /// While the underlying AMQP library is not thread-safe
    /// this client allows multiple threads to access the same client
    /// by synchronizing their access. Ideally you would just use a new connection per thread.
    lock: std.Io.Mutex = .init,
    io: std.Io,

    /// Initializes a new amqp connection.
    /// @borrow name
    /// @borrow configuration
    /// @borrow allocator
    pub fn init(io: std.Io, allocator: std.mem.Allocator, configuration: config.BaseConfig, name: []const u8) (MemError || AuthError || AmqpError)!Connection {
        log.debug("Initializing client .{s}", .{name});
        const channel_map = std.StringHashMapUnmanaged(Channel){};

        // Setup
        var timeout = configuration.config.timeout.toTimeval();
        const host = try allocator.dupeSentinel(u8, configuration.server.host, 0);
        defer allocator.free(host);
        const password = try allocator.dupeSentinel(u8, configuration.credentials.password, 0);
        defer allocator.free(password);
        const username = try allocator.dupeSentinel(u8, configuration.credentials.username, 0);
        defer allocator.free(username);

        var buf = try allocator.alloc(amqp.table_entry_t, 1);
        defer allocator.free(buf);

        buf[0] = .{
            .key = amqp.bytes_t.init("connection_name"),
            .value = .{
                .kind = amqp.AMQP_FIELD_KIND_BYTES,
                .value = .{
                    .bytes = amqp.bytes_t.init(name),
                },
            },
        };

        const table = amqp.table_t{
            .entries = buf.ptr,
            .num_entries = 1,
        };

        // Open the connection
        log.debug("Opening connection", .{});
        var connection = try open();
        errdefer close(&connection);

        // Open the socket
        log.debug("Opening socket", .{});
        var socket = try amqp.TcpSocket.new(&connection);
        try socket.open(host, configuration.server.port, &timeout);

        // Authenticate
        log.debug("Authenticating...", .{});
        connection.login_with_properties(
            "/",
            amqp.Connection.SaslAuth{
                .plain = .{
                    .username = username,
                    .password = password,
                },
            },
            .{
                .heartbeat = @max(0, configuration.server.heartbeat),
                .properties = &table,
            },
        ) catch |err| switch (err) {
            error.ConnectionClosed => {
                log.err("Failed to login with the given credentials.", .{});
                return error.AuthFailed;
            },
            else => |leftover| return leftover,
        };

        return .{
            .io = io,
            .number = last_connection.fetchAdd(1, .monotonic) + 1,
            .channels = channel_map,
            .socket = socket,
            .this = connection,
            .allocator = allocator,
        };
    }

    /// Open a new amqp connection.
    /// @note This allocates memory outside of zig allocator space (via C malloc)
    //        Each open() MUST have a matching close()!
    fn open() error{OutOfMemory}!amqp.Connection {
        return amqp.Connection.new();
    }

    fn close(conn: *amqp.Connection) void {
        conn.close(.REPLY_SUCCESS) catch |e| {
            log.warn("Received an error '{}' while closing amqp connection.", .{e});
        };
        conn.destroy() catch |e| {
            log.warn("Received an error '{}' while destroying amqp connection.", .{e});
        };
    }

    pub fn openChannel(self: *Connection, allocator: std.mem.Allocator, channel_name: []const u8, prefetch: u16) !void {
        // We lock before the lookup to avoid a race condition where two threads attempt to create a channel
        // with the same name simultainously.
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        if (self.channels.contains(channel_name)) return;

        log.debug("Opening channel: {s} = {}", .{ channel_name, self.counter });
        var amqp_channel = amqp.Channel{
            .connection = self.this,
            .number = self.counter,
        };

        _ = try amqp_channel.open();
        log.debug("Opened channel: {s} = {}", .{ channel_name, self.counter });
        self.counter += 1;

        try amqp_channel.basic_qos(0, prefetch, false);

        log.debug("Configured prefetch for {s}.", .{channel_name});

        try self.channels.put(allocator, channel_name, .init(amqp_channel));
        if (metric.enabled) metric.State.count(self.metrics, .channels_opened);
    }

    pub fn closeChannel(self: *Connection, channel_name: []const u8) !void {
        // We lock before the lookup to avoid a race condition where two threads attempt to create a channel
        // with the same name simultainously.
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        if (self.channels.fetchRemove(channel_name)) |entry| {
            try entry.value.this.close(.REPLY_SUCCESS);
            if (metric.enabled) metric.State.count(self.metrics, .channels_closed);
        }
    }

    pub fn declareExchange(
        self: *Connection,
        exchange: []const u8,
        type_: []const u8,
        extra: struct {
            passive: bool = false,
            durable: bool = true,
            internal: bool = false,
            auto_delete: bool = false,
            arguments: amqp.table_t = amqp.table_t.empty(),
        },
    ) !void {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);

        const rpc_channel = self.channels.get("__rpc") orelse return error.StateCorrupted;

        const exchange_bytes = amqp.bytes_t.init(exchange);
        const type_bytes = amqp.bytes_t.init(type_);

        try rpc_channel.this.exchange_declare(exchange_bytes, type_bytes, .{
            .passive = extra.passive,
            .durable = extra.durable,
            .internal = extra.internal,
            .auto_delete = extra.auto_delete,
            .arguments = extra.arguments,
        });
        if (metric.enabled) metric.State.count(self.metrics, .exchanges_declared);
    }

    pub fn declareQueue(
        self: *Connection,
        queue: ?[]const u8,
        extra: struct {
            passive: bool = false,
            durable: bool = false,
            exclusive: bool = false,
            auto_delete: bool = false,
            arguments: amqp.table_t = amqp.table_t.empty(),
        },
    ) ![]const u8 {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);

        const rpc_channel = self.channels.get("__rpc") orelse return error.StateCorrupted;

        const queue_bytes = if (queue) |q| amqp.bytes_t.init(q) else amqp.bytes_t.empty();

        const response = try rpc_channel.this.queue_declare(queue_bytes, .{
            .passive = extra.passive,
            .durable = extra.durable,
            .exclusive = extra.exclusive,
            .auto_delete = extra.auto_delete,
            .arguments = extra.arguments,
        });

        if (metric.enabled) metric.State.count(self.metrics, .queues_declared);
        return response.queue.slice() orelse unreachable;
    }

    pub fn bind(
        self: *Connection,
        allocator: std.mem.Allocator,
        consumer_tag: []const u8,
        queue: []const u8,
        route: []const u8,
        exchange: []const u8,
        opts: Client.BindOpts,
    ) !void {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);

        var rpc_channel = self.channels.getPtr(opts.channel_name orelse "__consume") orelse return error.StateCorrupted;

        const queue_bytes = amqp.bytes_t.init(queue);
        const route_bytes = amqp.bytes_t.init(route);
        const exchange_bytes = amqp.bytes_t.init(exchange);
        var table_buf: [3]amqp.table_entry_t = undefined;

        try rpc_channel.this.queue_bind(
            queue_bytes,
            exchange_bytes,
            route_bytes,
            bindArguments(&table_buf, self.origin, route, opts.own),
        );

        _ = try rpc_channel.this.basic_consume(queue_bytes, .{
            .no_local = false,
            .no_ack = false,
            .exclusive = false,
            .consumer_tag = amqp.bytes_t.init(consumer_tag),
        });

        const binding: Channel.Binding = try .init(allocator, queue, route, exchange, opts.own);
        errdefer binding.deinit(allocator);
        try rpc_channel.bindings.put(allocator, consumer_tag, binding);
    }

    pub fn unbind(
        self: *Connection,
        alloc: std.mem.Allocator,
        consumer_tag: []const u8,
        opts: Client.ChannelOpts,
    ) !void {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);

        const rpc_channel = self.channels.getPtr(opts.channel_name orelse "__consume") orelse return error.StateCorrupted;
        const binding = rpc_channel.bindings.get(consumer_tag) orelse return error.NotAConsumer;

        const queue_bytes = amqp.bytes_t.init(binding.queue);
        const route_bytes = amqp.bytes_t.init(binding.route);
        const exchange_bytes = amqp.bytes_t.init(binding.exchange);
        var table_buf: [3]amqp.table_entry_t = undefined;

        // The arguments are part of a binding's identity.
        try rpc_channel.this.queue_unbind(
            queue_bytes,
            exchange_bytes,
            route_bytes,
            bindArguments(&table_buf, self.origin, binding.route, binding.own),
        );

        const consumer_bytes = amqp.bytes_t.init(consumer_tag);
        _ = try rpc_channel.this.basic_cancel(consumer_bytes);

        const e = rpc_channel.bindings.fetchRemove(consumer_tag).?;
        alloc.free(e.key);
        e.value.deinit(alloc);
        if (metric.enabled) metric.State.count(self.metrics, .consumer_unbindings);
    }

    pub fn publish(
        self: *Connection,
        body: []const u8,
        exchange: []const u8,
        routing_key: []const u8,
        props: amqp.BasicProperties,
        opts: Client.ChannelOpts,
    ) !void {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);

        const route_bytes = amqp.bytes_t.init(routing_key);
        const exchange_bytes = amqp.bytes_t.init(exchange);
        const body_bytes = amqp.bytes_t.init(body);

        const rpc_channel = self.channels.get(opts.channel_name orelse "__publish") orelse return error.StateCorrupted;

        try rpc_channel.this.basic_publish(
            exchange_bytes,
            route_bytes,
            body_bytes,
            props,
            .{ .mandatory = true, .immediate = false },
        );
    }

    pub fn getReturns(self: *Connection, timeout: ?i64) !?Client.ReturnedMessage {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        var timeval = std.c.timeval{
            .sec = 0,
            .usec = @truncate(@divFloor(timeout orelse 0, std.time.ns_per_us)),
        };

        const frame = try self.this.simple_wait_frame(if (timeout != null) &timeval else null);
        switch (frame.frame_type) {
            .METHOD => {
                switch (frame.payload.method.id) {
                    .BASIC_RETURN => {
                        if (self.getById(frame.channel)) |c| {
                            var message = try c.this.read_message(0);
                            defer message.destroy();
                            const decoded_meta = frame.payload.method.decoded orelse return error.MalformedFrame;
                            const meta: *amqp.amqp_basic_return_t = @ptrCast(@alignCast(decoded_meta));

                            log.err("Found unrouted message", .{});

                            return .{
                                .allocator = self.allocator,
                                .exchange = try self.allocator.dupe(u8, meta.exchange.slice() orelse return error.MissingExchange),
                                .routing_key = try self.allocator.dupe(u8, meta.routing_key.slice() orelse return error.MissingRoutingKey),
                                .message = .{
                                    .basic_properties = try dupeProperties(self.allocator, &message.properties),
                                    .body = try self.allocator.dupe(u8, message.body.slice() orelse return error.MissingBody),
                                },
                            };
                        }
                        return error.InvalidChannel;
                    },
                    .CHANNEL_CLOSE => {
                        log.err("Channel was closed.", .{});
                        return error.ChannelClosed;
                    },
                    .CONNECTION_CLOSE => {
                        log.err("Connection was closed.", .{});
                        return error.ConnectionClosed;
                    },
                    else => |mi| {
                        log.err("Found method '{}' while reading a message.", .{mi});
                        return error.UnexpectedMethod;
                    },
                }
            },
            else => |f| {
                log.warn("Received a frame of type '{}' while waiting for returns.", .{f});
                return null;
            },
        }
    }

    pub fn consume(self: *Connection, timeout: i64) !?Client.Response {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        var timeval = std.c.timeval{
            .sec = 0,
            .usec = @truncate(@divFloor(timeout, std.time.ns_per_us)),
        };

        log.debug("Attempting to consume", .{});

        var envelope = self.this.consume_message(&timeval, 0) catch |e| switch (e) {
            error.Timeout => return null,
            error.UnexpectedState => {
                const frame = try self.this.simple_wait_frame(null);
                switch (frame.frame_type) {
                    .METHOD => {
                        switch (frame.payload.method.id) {
                            .BASIC_RETURN => {
                                if (self.getById(frame.channel)) |c| {
                                    var message = try c.this.read_message(0);
                                    defer message.destroy();
                                    const decoded_meta = frame.payload.method.decoded orelse return error.MalformedFrame;
                                    const meta: *amqp.amqp_basic_return_t = @ptrCast(@alignCast(decoded_meta));

                                    log.err("Unrouted message", .{});

                                    return .{
                                        .returned = .{
                                            .allocator = self.allocator,
                                            .exchange = try self.allocator.dupe(u8, meta.exchange.slice() orelse unreachable),
                                            .routing_key = try self.allocator.dupe(u8, meta.routing_key.slice() orelse unreachable),
                                            .message = .{
                                                .basic_properties = try dupeProperties(self.allocator, &message.properties),
                                                .body = try self.allocator.dupe(u8, message.body.slice() orelse unreachable),
                                            },
                                        },
                                    };
                                }
                                return error.InvalidChannel;
                            },
                            .CHANNEL_CLOSE => {
                                log.err("Channel was closed.", .{});
                                return error.ChannelClosed;
                            },
                            .CONNECTION_CLOSE => {
                                log.err("Connection was closed.", .{});
                                return error.ConnectionClosed;
                            },
                            else => |mi| {
                                log.err("Found method '{}' while reading a message.", .{mi});
                                return error.UnexpectedMethod;
                            },
                        }
                    },
                    else => |f| {
                        log.err("Received a frame of type '{}' while consuming message.", .{f});
                        return error.UnexpectedFrame;
                    },
                }
            },
            else => |le| return le,
        };
        defer envelope.destroy();

        const response: Client.Response = .{
            .incoming = .{
                .consumer_tag = try self.allocator.dupe(u8, envelope.consumer_tag.slice() orelse unreachable),
                .delivery_tag = envelope.delivery_tag,
                .connection = self.number,
                .exchange = try self.allocator.dupe(u8, envelope.exchange.slice() orelse unreachable),
                .routing_key = try self.allocator.dupe(u8, envelope.routing_key.slice() orelse unreachable),
                .redelivered = envelope.redelivered != 0,
                .message = .{
                    .basic_properties = try dupeProperties(self.allocator, &envelope.message.properties),
                    .body = try self.allocator.dupe(u8, envelope.message.body.slice() orelse unreachable),
                },
                .allocator = self.allocator,
            },
        };

        log.debug(
            "[{}] Consumed a message on {s} from {s}/{s}:\n\t{s}",
            .{
                response.incoming.delivery_tag,
                response.incoming.consumer_tag,
                response.incoming.exchange,
                response.incoming.routing_key,
                response.incoming.message.body,
            },
        );

        return response;
    }

    pub fn reset(self: *Connection) void {
        self.this.maybe_release_buffers();
    }

    pub fn ack(
        self: *Connection,
        delivery_tag: u64,
        opts: Client.ChannelOpts,
    ) !void {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        const rpc_channel = self.channels.get(opts.channel_name orelse "__consume") orelse return error.StateCorrupted;
        try rpc_channel.this.basic_ack(delivery_tag, opts.multiple);
    }

    pub fn reject(
        self: *Connection,
        delivery_tag: u64,
        requeue: bool,
        opts: Client.ChannelOpts,
    ) !void {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        const rpc_channel = self.channels.get(opts.channel_name orelse "__consume") orelse return error.StateCorrupted;
        try rpc_channel.this.basic_reject(delivery_tag, requeue);
    }

    /// Closes the connection and frees everything. One that is `lost` is
    /// only dropped: each goodbye would wait for an answer that isn't coming.
    pub fn deinit(self: *Connection, allocator: std.mem.Allocator, lost: bool) void {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);

        var channelIt = self.channels.iterator();

        while (channelIt.next()) |channel| {
            if (!lost) channel.value_ptr.this.close(.REPLY_SUCCESS) catch |e| {
                log.warn("Failed to close channel '{s}' with error {}.", .{ channel.key_ptr.*, e });
            };
            channel.value_ptr.deinit(allocator);
        }

        self.channels.deinit(allocator);

        if (!lost) return close(&self.this);
        self.this.destroy() catch |e| {
            log.warn("Received an error '{}' while destroying amqp connection.", .{e});
        };
    }

    /// Whether deliveries may arrive on this connection.
    fn hasConsumers(self: *Connection) bool {
        var it = self.channels.valueIterator();
        while (it.next()) |c| if (c.bindings.count() > 0) return true;
        return false;
    }

    fn getById(self: *Connection, id: u16) ?*Channel {
        var it = self.channels.iterator();
        while (it.next()) |c| {
            if (c.value_ptr.this.number == id) {
                return c.value_ptr;
            }
        }
        return null;
    }
};

/// The current state of the client.
state: State,

/// The user configuration applied to the client.
configuration: *config.BaseConfig,

/// An allocator used to allocate internal resources for the lifetime of the client.
/// @lifetime The allocator needs to outlive the client.
allocator: std.mem.Allocator,

/// The name of this client.
/// @lifetime From client initialization to client deinitialization.
/// @ownership `AmqpClient` instance
name: []const u8,

/// The current connection or null if disconnected.
connection: ?*Connection = null,
metrics: if (metric.enabled) ?*metric.State else void = if (metric.enabled) null else {},

/// The internal id of the client
/// NOTE: This should only be used to obtain a proper client id from
/// a client registry.
id: []const u8,

/// Stamped on every message (`Client.origin_header`). A client on its own
/// has its id for one; the factory gives all of a mount's the same, as the
/// one that publishes isn't the one that consumes.
/// @borrow
origin: []const u8,

/// Returned messages `service` came across, for the next `getReturns`.
returns: std.ArrayList(Client.ReturnedMessage) = .empty,

/// The client lock (re-entrant: connect/disconnect paths nest). Held for
/// the whole of every operation, as `service` runs beside the lease's holder.
mutex: @import("kw-core").sync.RecursiveMutex = .init,
/// The I/O instance the lock and the file-backed clients go through.
io: std.Io,

/// Ensure that the current state matches the provided state or fail with `StateErrror.InvalidState`
fn ensureState(self: *AmqpClient, state: State) anyerror!void {
    if (self.state == .invalid) return error.DeadClient;
    switch (state) {
        .invalid => return error.Unexpected,
        .disconnected => if (self.state == .connected) try disconnect(self),
        .connected => if (self.state == .disconnected) try connect(self),
    }
    if (self.state != state) return StateError.InvalidState;
}

/// Initializes a new empty client in a disconnected state.
/// @borrow allocator
/// @borrow configuration
/// @own name
pub fn init(io: std.Io, allocator: std.mem.Allocator, configuration: *config.BaseConfig, name: []const u8) MemError!AmqpClient {
    const own_name = try allocator.dupe(u8, name);
    var nonce: u128 = undefined;
    io.random(std.mem.asBytes(&nonce));
    const id = try allocator.print("ti_{s}_{x}", .{ own_name, nonce });
    return .{
        .io = io,
        .allocator = allocator,
        .configuration = configuration,
        .name = own_name,
        .state = .disconnected,
        .id = id,
        .origin = id,
    };
}

pub fn deinit(self: *AmqpClient) void {
    self.allocator.free(self.name);
    self.dropConnection(.close);
    for (self.returns.items) |*r| r.deinit();
    self.returns.deinit(self.allocator);
    self.state = .invalid;
    self.allocator.free(self.id);
}

/// Closes and frees the connection, if there is one.
fn dropConnection(self: *AmqpClient, how: enum { close, lost }) void {
    const conn = self.connection orelse return;
    conn.deinit(self.allocator, how == .lost);
    self.allocator.destroy(conn);
    self.connection = null;
    if (self.state == .connected) self.state = .disconnected;
}

/// Keeps an idle connection alive. rabbitmq-c sends and expects heartbeats
/// only while it waits for a frame, so a client that nobody uses goes quiet
/// and the broker drops it; the first publish after that is written to a
/// dead socket and lost. A consumer's connection is polled by its loop, and
/// its deliveries aren't ours to read.
fn service(ptr: *anyopaque) void {
    const self = getSelf(ptr);
    if (!self.mutex.tryLock()) return;
    defer self.mutex.unlock(self.io);
    const conn = self.connection orelse return;
    if (conn.hasConsumers()) return;
    while (conn.getReturns(0)) |maybe_returned| {
        var returned = maybe_returned orelse return;
        self.returns.append(self.allocator, returned) catch returned.deinit();
    } else |e| if (e != error.Timeout) {
        log.warn("Client '{s}' lost its connection while idle: {t}.", .{ self.name, e });
        self.dropConnection(.lost);
    }
}

fn connectionNumber(ptr: *anyopaque) ?u64 {
    const self = getSelf(ptr);
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    return if (self.connection) |conn| conn.number else null;
}

pub fn reset(ptr: *anyopaque) void {
    const self = getSelf(ptr);
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (self.connection) |conn| {
        conn.reset();
    }
}

pub fn connect(ptr: *anyopaque) !void {
    var self = getSelf(ptr);
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    errdefer {
        log.err("Failed to connect.", .{});
    }

    if (self.state == .connected) {
        try disconnect(self);
    }

    if (self.connection != null) {
        log.warn("Cleaning up existing connection! Client '{s}' state is invalid.", .{self.name});
        self.dropConnection(.lost);
    }

    const cptr = try self.allocator.create(Connection);
    cptr.* = Connection.init(
        self.io,
        self.allocator,
        self.configuration.*,
        self.name,
    ) catch |e| {
        self.allocator.destroy(cptr);
        return recategorizeError(e);
    };

    cptr.origin = self.origin;
    if (metric.enabled) cptr.metrics = self.metrics;
    self.connection = cptr;
    self.state = .connected;
    // `handleDisconnect` may have dropped it already.
    errdefer self.dropConnection(.lost);

    openChannel(self, "__rpc") catch |e| try self.handleDisconnect(e, cptr);
    openChannel(self, "__publish") catch |e| try self.handleDisconnect(e, cptr);
    openChannel(self, "__consume") catch |e| try self.handleDisconnect(e, cptr);

    try self.connection.?.declareExchange(grave, "headers", .{});
}

fn ensureConnected(self: *AmqpClient) !*Connection {
    try self.ensureState(.connected);
    return self.connection orelse error.StateCorrupted;
}

pub fn disconnect(ptr: *anyopaque) !void {
    var self = getSelf(ptr);
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    switch (self.state) {
        .connected => {},
        .invalid => return StateError.InvalidState,
        .disconnected => return,
    }
    self.dropConnection(.close);
}

pub fn openChannel(ptr: *anyopaque, name: []const u8) !void {
    var self = getSelf(ptr);
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    var conn = try self.ensureConnected();
    conn.openChannel(self.allocator, name, self.configuration.config.prefetch) catch |e| try self.handleDisconnect(e, conn);
}

pub fn closeChannel(ptr: *anyopaque, name: []const u8) !void {
    var self = getSelf(ptr);
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    var conn = try self.ensureConnected();

    conn.closeChannel(name) catch |e| try self.handleDisconnect(e, conn);
}

pub fn declareEphemeralQueue(ptr: *anyopaque) ![]const u8 {
    return declareEphemeralQueueFor(getSelf(ptr), null);
}

/// Declares an ephemeral queue that will be bound to `exchange`, when that is
/// known.
fn declareEphemeralQueueFor(self: *AmqpClient, exchange: ?[]const u8) ![]const u8 {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    var conn = try self.ensureConnected();

    var table_buf: [1]amqp.table_entry_t = undefined;
    const table = ephemeralArguments(&table_buf, exchange);

    return conn.declareQueue(null, .{
        .passive = false,
        .durable = false,
        .exclusive = true,
        .auto_delete = true,
        .arguments = table,
    }) catch |e| {
        try self.handleDisconnect(e, conn);
        unreachable;
    };
}

/// The arguments of an ephemeral queue: what it rejects goes to the grave,
/// unless it reads from there. Every client reads the grave, so a dead letter
/// that they reject would come back to all of them, once for each of them,
/// and the broker doesn't break a cycle that has a rejection in it.
fn ephemeralArguments(buf: *[1]amqp.table_entry_t, exchange: ?[]const u8) amqp.table_t {
    if (exchange) |e| if (std.mem.eql(u8, e, grave)) return .empty();
    buf[0] = .{
        .key = amqp.bytes_t.init("x-dead-letter-exchange"),
        .value = .{
            .kind = amqp.AMQP_FIELD_KIND_UTF8,
            .value = .{ .bytes = amqp.bytes_t.init(grave) },
        },
    };
    return .{ .entries = buf, .num_entries = buf.len };
}

/// The arguments of a binding. None takes everything, on a headers exchange;
/// `own` takes what this origin published under `publisher_key`. The broker
/// passes over arguments that begin with `x-`, as both of these do, unless
/// it's told `all-with-x`.
fn bindArguments(buf: *[3]amqp.table_entry_t, origin: []const u8, publisher_key: []const u8, own: bool) amqp.table_t {
    if (!own) return .empty();
    const arguments = [_][2][]const u8{
        .{ "x-match", "all-with-x" },
        .{ Client.origin_header, origin },
        .{ Client.publisher_header, publisher_key },
    };
    for (buf, arguments) |*entry, argument| entry.* = .{
        .key = amqp.bytes_t.init(argument[0]),
        .value = .{
            .kind = amqp.AMQP_FIELD_KIND_UTF8,
            .value = .{ .bytes = amqp.bytes_t.init(argument[1]) },
        },
    };
    return .{ .entries = buf, .num_entries = buf.len };
}

pub fn declareDurableQueue(ptr: *anyopaque, queue: []const u8) ![]const u8 {
    var self = getSelf(ptr);
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    var conn = try self.ensureConnected();

    return conn.declareQueue(queue, .{
        .passive = false,
        .durable = true,
        .exclusive = false,
        .auto_delete = false,
        .arguments = amqp.table_t.empty(),
    }) catch |e| {
        try self.handleDisconnect(e, conn);
        unreachable;
    };
}

pub fn bind(
    ptr: *anyopaque,
    queue: ?[]const u8,
    route: []const u8,
    exchange: []const u8,
    opts: Client.BindOpts,
) ![]const u8 {
    var self = getSelf(ptr);
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    var conn = try self.ensureConnected();

    const declared_queue =
        if (queue) |q|
            try declareDurableQueue(self, q)
        else
            try self.declareEphemeralQueueFor(exchange);

    const alloc = self.allocator;
    // log.info("Requested consumer tag: {?s}: {s}/{s}/{?s}", .{ opts.consumer_tag, exchange, route, queue });
    const consumer_tag = if (opts.consumer_tag) |tag| try alloc.dupe(u8, tag) else try alloc.print("{s}-{s}.{s}.{s}-{s}", .{ self.name, declared_queue, route, exchange, opts.channel_name orelse "__consume" });
    errdefer alloc.free(consumer_tag);

    conn.bind(
        alloc,
        consumer_tag,
        declared_queue,
        route,
        exchange,
        opts,
    ) catch |e| try self.handleDisconnect(e, conn);

    log.debug("[{s}] Binding {s}/{s} to queue {s} on channel {s}.", .{
        consumer_tag,
        exchange,
        route,
        declared_queue,
        opts.channel_name orelse "__consume",
    });

    if (metric.enabled) metric.State.count(self.metrics, .consumer_bindings);
    return consumer_tag;
}

pub fn unbind(
    ptr: *anyopaque,
    consumer_tag: []const u8,
    opts: Client.ChannelOpts,
) !void {
    var self = getSelf(ptr);
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    var conn = try self.ensureConnected();
    const alloc = self.allocator;

    log.debug("[{s}] Unbinding from channel {s}.", .{
        consumer_tag,
        opts.channel_name orelse "__consume",
    });

    conn.unbind(
        alloc,
        consumer_tag,
        opts,
    ) catch |e| try self.handleDisconnect(e, conn);
}

pub fn consume(ptr: *anyopaque, timeout: i64) !?Client.Response {
    var self = getSelf(ptr);
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    errdefer if (metric.enabled) metric.State.count(self.metrics, .consume_errors);
    var conn = try self.ensureConnected();

    return conn.consume(timeout) catch |e| {
        try self.handleDisconnect(e, conn);
        unreachable;
    };
}

pub fn getReturns(ptr: *anyopaque, timeout: i64) !?Client.ReturnedMessage {
    var self = getSelf(ptr);
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (self.returns.items.len > 0) return self.returns.orderedRemove(0);
    var conn = try self.ensureConnected();

    return conn.getReturns(timeout) catch |e| {
        if (e == error.Timeout) return null;
        try self.handleDisconnect(e, conn);
        unreachable;
    };
}

/// Whether a delivery came on a connection that is gone. Settling it would
/// reconnect, and then name a tag the new connection never saw, which the
/// broker answers by closing the channel.
fn outdated(self: *AmqpClient, delivery_tag: u64, opts: Client.ChannelOpts) bool {
    const wanted = opts.connection orelse return false;
    if (self.connection) |conn| if (conn.number == wanted) return false;
    log.debug("[{}] Not settling a delivery of closed connection {}.", .{ delivery_tag, wanted });
    return true;
}

pub fn ack(
    ptr: *anyopaque,
    delivery_tag: u64,
    opts: Client.ChannelOpts,
) !void {
    var self = getSelf(ptr);
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (self.outdated(delivery_tag, opts)) return;
    errdefer if (metric.enabled) metric.State.count(self.metrics, .ack_errors);
    var conn = try self.ensureConnected();
    conn.ack(delivery_tag, opts) catch |e| try self.handleDisconnect(e, conn);
    if (metric.enabled) metric.State.count(self.metrics, .acked);
    log.debug("[{}] Acknowledging message", .{delivery_tag});
}

pub fn reject(
    ptr: *anyopaque,
    delivery_tag: u64,
    requeue: bool,
    opts: Client.ChannelOpts,
) !void {
    var self = getSelf(ptr);
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (self.outdated(delivery_tag, opts)) return;
    errdefer if (metric.enabled) metric.State.count(self.metrics, .reject_errors);
    var conn = try self.ensureConnected();
    conn.reject(delivery_tag, requeue, opts) catch |e| try self.handleDisconnect(e, conn);
    if (metric.enabled) metric.State.count(self.metrics, .rejected);
    log.debug("[{}] Rejecting message", .{delivery_tag});
}

pub fn publish(
    ptr: *anyopaque,
    message: schema.SendMessage,
    opts: Client.ChannelOpts,
) !void {
    var self = getSelf(ptr);
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    errdefer if (metric.enabled) metric.State.count(self.metrics, .broker_publish_errors);
    var conn = try self.ensureConnected();

    // Legacy per-message correlation id: only forwarded when the caller set one.
    // (The auto-generated UUIDv7 fallback was dropped with the uuid dependency; nothing consumed it.)
    const correlation_id = amqp.bytes_t.init(message.options.correlation_id orelse "");

    const content_type = amqp.bytes_t.init(message.options.content_type);

    var props = amqp.BasicProperties.init(.{
        .correlation_id = correlation_id,
        .content_type = content_type,
        .delivery_mode = 2,
    });

    if (message.options.reply_to) |r| {
        props.set(.reply_to, amqp.bytes_t.init(r));
    }

    var buf: [32]u8 = undefined;
    if (message.options.expiration) |r| {
        const size = std.fmt.printInt(&buf, r, 10, .lower, .{});
        props.set(.expiration, amqp.bytes_t.init(buf[0..size]));
    }

    var table_buf: [3]amqp.table_entry_t = undefined;
    const table = publishHeaders(&table_buf, self.origin, message.options);

    props.set(.headers, table);

    conn.publish(
        message.body,
        message.options.exchange,
        message.options.routing_key,
        props,
        opts,
    ) catch |e| try self.handleDisconnect(e, conn);
    if (metric.enabled) metric.State.count(self.metrics, .broker_publishes);

    if (std.mem.startsWith(u8, message.body, "ZPCK")) {
        log.debug(
            "[{s}] Publishing to <{s}>{s}/{s}:\n\t<zpack {d} bytes>",
            .{
                correlation_id.slice().?,
                message.options.publisher_key,
                message.options.exchange,

                message.options.routing_key,
                message.body.len,
            },
        );
    } else {
        log.debug(
            "[{s}] Publishing to <{s}>{s}/{s}:\n\t{s}",
            .{
                correlation_id.slice().?,
                message.options.publisher_key,
                message.options.exchange,

                message.options.routing_key,
                message.body,
            },
        );
    }
}

/// The AMQP headers of an outgoing message: always the publisher key and the
/// origin, plus the replay marker for replayed publishes. A replay's origin
/// is whoever replays it: the process that recorded it may be gone, and
/// nobody would get its dead letter. `buf` backs the returned table.
fn publishHeaders(buf: *[3]amqp.table_entry_t, origin: []const u8, options: schema.MessageOptions) amqp.table_t {
    var n: usize = 0;
    buf[n] = .{
        .key = amqp.bytes_t.init(Client.publisher_header),
        .value = .{
            .kind = amqp.AMQP_FIELD_KIND_BYTES,
            .value = .{ .bytes = amqp.bytes_t.init(options.publisher_key) },
        },
    };
    n += 1;
    buf[n] = .{
        .key = amqp.bytes_t.init(Client.origin_header),
        .value = .{
            .kind = amqp.AMQP_FIELD_KIND_UTF8,
            .value = .{ .bytes = amqp.bytes_t.init(origin) },
        },
    };
    n += 1;
    if (options.replay) {
        buf[n] = .{
            .key = amqp.bytes_t.init(Client.replay_header),
            .value = .{
                .kind = amqp.AMQP_FIELD_KIND_BYTES,
                .value = .{ .bytes = amqp.bytes_t.init("1") },
            },
        };
        n += 1;
    }
    return .{ .entries = buf[0..n].ptr, .num_entries = @intCast(n) };
}

fn recategorizeError(err: anyerror) anyerror {
    return switch (err) {
        error.ConnectionClosed,
        error.SocketClosed,
        error.SocketError,
        error.HostnameResolutionFailed,
        error.InvalidState,
        error.HeartbeatTimeout,
        error.Timeout,
        error.UnexpectedState,
        => error.Disconnected,
        else => err,
    };
}

fn handleDisconnect(self: *AmqpClient, err: anyerror, conn: *Connection) !void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    return switch (recategorizeError(err)) {
        error.Disconnected,
        => {
            log.err("Client '{s}' was disconnected with error: {}.", .{ self.name, err });
            // Dropped already when the failure passed through here before.
            if (self.connection == conn) self.dropConnection(.lost);
            return error.Disconnected;
        },
        else => err,
    };
}

fn tryDupe(allocator: std.mem.Allocator, buf: ?amqp.bytes_t) error{OutOfMemory}!?[]u8 {
    if (buf) |b| {
        const slice = b.slice() orelse unreachable;
        const res = try allocator.dupe(u8, slice);
        return res;
    }

    return null;
}

/// The properties of a received message, allocated. Only its text headers are
/// kept: ours are all text, and what others add must not keep the message
/// from its handler. The broker adds a list (`x-death`) to every dead letter.
fn dupeProperties(allocator: std.mem.Allocator, bp: *amqp.BasicProperties) !Client.Properties {
    var props: Client.Properties = .{};
    errdefer props.deinit(allocator);

    props.correlation_id = try tryDupe(allocator, bp.get(.correlation_id));
    props.reply_to = try tryDupe(allocator, bp.get(.reply_to));
    props.content_type = try tryDupe(allocator, bp.get(.content_type));

    const headers: ?amqp.table_t = bp.get(.headers);
    if (headers) |h| out: {
        if (h.entries == null or h.num_entries == 0) break :out;

        for (0..@intCast(h.num_entries)) |i| {
            const entry: amqp.table_entry_t = h.entries.?[i];
            switch (entry.value.kind) {
                amqp.AMQP_FIELD_KIND_BYTES, amqp.AMQP_FIELD_KIND_UTF8 => {},
                else => continue,
            }
            try putHeader(allocator, &props.headers, entry.key.slice() orelse "", entry.value.value.bytes.slice() orelse "");
        }
    }

    return props;
}

/// Copies a header into `headers`. The last one of a name wins.
fn putHeader(
    allocator: std.mem.Allocator,
    headers: *std.StringHashMapUnmanaged([]const u8),
    name: []const u8,
    value: []const u8,
) error{OutOfMemory}!void {
    const own_value = try allocator.dupe(u8, value);
    errdefer allocator.free(own_value);
    if (headers.getPtr(name)) |old| {
        allocator.free(old.*);
        old.* = own_value;
        return;
    }
    const own_name = try allocator.dupe(u8, name);
    errdefer allocator.free(own_name);
    try headers.put(allocator, own_name, own_value);
}

fn getId(ptr: *anyopaque) []const u8 {
    const self = getSelf(ptr);
    return self.id;
}

fn getSelf(ptr: *anyopaque) *AmqpClient {
    return @ptrCast(@alignCast(ptr));
}

/// The factory of a mount's real clients (`base_client.zig`; the test
/// client's `forMount` has the same type). The mount's environment is not
/// used.
pub fn forMount(io: std.Io, allocator: std.mem.Allocator, mount: factory.Mount) anyerror!factory.Factory {
    const origin = if (mount.origin) |o| try allocator.dupe(u8, o) else origin: {
        var nonce: u128 = undefined;
        io.random(std.mem.asBytes(&nonce));
        break :origin try allocator.print("anon_{s}_{x:0>32}", .{ mount.key, nonce });
    };
    errdefer allocator.free(origin);
    const f = try allocator.create(Factory);
    f.* = .{ .io = io, .allocator = allocator, .configuration = mount.configuration, .origin = origin, .metrics = mount.metrics };
    return .{ .ptr = f, .vtable = &.{ .make = Factory.make, .deinit = Factory.deinit } };
}

/// Makes `AmqpClient`s on the heap, each counting into the mount's metrics.
const Factory = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    configuration: *config.BaseConfig,
    /// Owned; the clients borrow it.
    origin: []const u8,
    metrics: if (metric.enabled) ?*metric.State else void,

    fn make(ptr: *anyopaque, name: []const u8) anyerror!factory.Member {
        const self: *Factory = @ptrCast(@alignCast(ptr));
        const c = try self.allocator.create(AmqpClient);
        errdefer self.allocator.destroy(c);
        c.* = try init(self.io, self.allocator, self.configuration, name);
        c.origin = self.origin;
        if (metric.enabled) c.metrics = self.metrics;
        return .{ .client = c.client(), .connected = isConnected, .destroy = destroy, .service = service };
    }

    fn deinit(ptr: *anyopaque) void {
        const self: *Factory = @ptrCast(@alignCast(ptr));
        self.allocator.free(self.origin);
        self.allocator.destroy(self);
    }

    fn isConnected(ptr: *anyopaque) bool {
        return connectionNumber(ptr) != null;
    }

    fn destroy(ptr: *anyopaque) void {
        const self = getSelf(ptr);
        const allocator = self.allocator;
        self.deinit();
        allocator.destroy(self);
    }
};

pub fn client(self: *AmqpClient) Client {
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
            .connection = connectionNumber,
        },
        .ptr = self,
    };
}

test "publishHeaders names the publisher and the origin, and marks only replays" {
    var buf: [3]amqp.table_entry_t = undefined;
    const base: schema.MessageOptions = .{ .exchange = "e", .routing_key = "r", .publisher_key = "pk", .norecord = false };

    const live = publishHeaders(&buf, "me", base);
    try std.testing.expectEqual(@as(usize, 2), @as(usize, @intCast(live.num_entries)));
    try std.testing.expectEqualStrings("x-publisher-key", live.entries.?[0].key.slice().?);
    try std.testing.expectEqualStrings("x-origin", live.entries.?[1].key.slice().?);
    try std.testing.expectEqualStrings("me", live.entries.?[1].value.value.bytes.slice().?);

    var replayed_options = base;
    replayed_options.replay = true;
    const replayed = publishHeaders(&buf, "me", replayed_options);
    try std.testing.expectEqual(@as(usize, 3), @as(usize, @intCast(replayed.num_entries)));
    try std.testing.expectEqualStrings("pk", replayed.entries.?[0].value.value.bytes.slice().?);
    try std.testing.expectEqualStrings("me", replayed.entries.?[1].value.value.bytes.slice().?);
    try std.testing.expectEqualStrings(Client.replay_header, replayed.entries.?[2].key.slice().?);
}

test "a binding takes everything, or only its own origin's messages of one publisher" {
    var buf: [3]amqp.table_entry_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), bindArguments(&buf, "me", "heartbeat", false).num_entries);

    const own = bindArguments(&buf, "me", "heartbeat", true);
    try std.testing.expectEqual(@as(c_int, 3), own.num_entries);
    for ([_][2][]const u8{
        // Anything else and the broker ignores the other two, silently.
        .{ "x-match", "all-with-x" },
        .{ "x-origin", "me" },
        .{ "x-publisher-key", "heartbeat" },
    }, 0..) |expected, i| {
        const entry = own.entries.?[i];
        try std.testing.expectEqualStrings(expected[0], entry.key.slice().?);
        // The broker refuses an x-match of any other type.
        try std.testing.expectEqual(amqp.AMQP_FIELD_KIND_UTF8, entry.value.kind);
        try std.testing.expectEqualStrings(expected[1], entry.value.value.bytes.slice().?);
    }
}

/// A header as the broker client hands it over.
fn testHeader(name: []const u8, value: amqp.field_value_t) amqp.table_entry_t {
    return .{ .key = amqp.bytes_t.init(name), .value = value };
}

fn testText(kind: u8, text: []const u8) amqp.field_value_t {
    return .{ .kind = kind, .value = .{ .bytes = amqp.bytes_t.init(text) } };
}

fn dupeAndFree(allocator: std.mem.Allocator, bp: *amqp.BasicProperties) !void {
    var props = try dupeProperties(allocator, bp);
    props.deinit(allocator);
}

test "a dead letter keeps its text headers, and the broker's others don't fail it" {
    const a = std.testing.allocator;
    var entries = [_]amqp.table_entry_t{
        testHeader("x-death", .{ .kind = amqp.AMQP_FIELD_KIND_ARRAY, .value = .{ .array = .empty() } }),
        testHeader("x-first-death-reason", testText(amqp.AMQP_FIELD_KIND_UTF8, "expired")),
        testHeader("count", .{ .kind = amqp.AMQP_FIELD_KIND_I64, .value = .{ .i64 = 3 } }),
        testHeader("none", .{ .kind = amqp.AMQP_FIELD_KIND_VOID, .value = .{ .i64 = 0 } }),
        testHeader("empty", testText(amqp.AMQP_FIELD_KIND_UTF8, "")),
        testHeader("twice", testText(amqp.AMQP_FIELD_KIND_BYTES, "first")),
        testHeader("twice", testText(amqp.AMQP_FIELD_KIND_BYTES, "last")),
        testHeader("x-publisher-key", testText(amqp.AMQP_FIELD_KIND_BYTES, "client-heartbeat")),
    };
    const table: amqp.table_t = .{ .entries = &entries, .num_entries = entries.len };
    var bp: amqp.BasicProperties = .init(.{ .content_type = amqp.bytes_t.init("application/json"), .headers = table });

    var props = try dupeProperties(a, &bp);
    defer props.deinit(a);
    try std.testing.expectEqualStrings("application/json", props.content_type.?);
    try std.testing.expectEqualStrings("expired", props.headers.get("x-first-death-reason").?);
    try std.testing.expectEqualStrings("", props.headers.get("empty").?);
    try std.testing.expectEqualStrings("last", props.headers.get("twice").?);
    try std.testing.expectEqualStrings("client-heartbeat", props.headers.get("x-publisher-key").?);
    try std.testing.expectEqual(@as(u32, 4), props.headers.count());

    try std.testing.checkAllAllocationFailures(a, dupeAndFree, .{&bp});
}

test "ephemeral queues send what they reject to the grave, except the ones that read it" {
    var buf: [1]amqp.table_entry_t = undefined;
    for ([_]?[]const u8{ null, "amq.topic", "kw.graveyard" }) |exchange| {
        const table = ephemeralArguments(&buf, exchange);
        try std.testing.expectEqual(@as(c_int, 1), table.num_entries);
        try std.testing.expectEqualStrings("x-dead-letter-exchange", table.entries.?[0].key.slice().?);
        try std.testing.expectEqualStrings("kw.grave", table.entries.?[0].value.value.bytes.slice().?);
    }
    try std.testing.expectEqual(@as(c_int, 0), ephemeralArguments(&buf, "kw.grave").num_entries);
}

test "the real factory makes disconnected clients that count into the mount's metrics" {
    const a = std.testing.allocator;
    var conf: config.BaseConfig = .{ .credentials = .{ .username = "", .password = "" } };
    var environ: std.process.Environ.Map = .init(a);
    defer environ.deinit();
    var state: metric.State = .{};
    var mount: factory.Mount = .{ .key = "amqp", .configuration = &conf, .environ = &environ };
    _ = .{ &state, &mount };
    if (metric.enabled) mount.metrics = &state;

    const f = try forMount(std.testing.io, a, mount);
    defer f.deinit();
    const member = try f.make("amqp-7");
    defer member.deinit();
    try std.testing.expect(!member.isConnected());
    try std.testing.expect(std.mem.startsWith(u8, member.client.id(), "ti_amqp-7_"));
    const made = getSelf(member.client.ptr);
    try std.testing.expectEqual(&conf, made.configuration);
    if (metric.enabled) try std.testing.expectEqual(&state, made.metrics.?);
}

fn makeFactory(a: std.mem.Allocator, mount: factory.Mount) !void {
    (try forMount(std.testing.io, a, mount)).deinit();
}

test "a mount's clients share one origin, which no other mount has unless it is given" {
    const a = std.testing.allocator;
    var conf: config.BaseConfig = .{ .credentials = .{ .username = "", .password = "" } };
    var environ: std.process.Environ.Map = .init(a);
    defer environ.deinit();
    var mount: factory.Mount = .{ .key = "amqp", .configuration = &conf, .environ = &environ };

    const f = try forMount(std.testing.io, a, mount);
    defer f.deinit();
    const other = try forMount(std.testing.io, a, mount);
    defer other.deinit();
    const publisher = try f.make("amqp-0");
    defer publisher.deinit();
    const consumer = try f.make("amqp-1");
    defer consumer.deinit();
    const stranger = try other.make("amqp-0");
    defer stranger.deinit();
    const origin = getSelf(publisher.client.ptr).origin;
    try std.testing.expect(std.mem.startsWith(u8, origin, "anon_amqp_"));
    try std.testing.expectEqualStrings(origin, getSelf(consumer.client.ptr).origin);
    try std.testing.expect(!std.mem.eql(u8, origin, getSelf(stranger.client.ptr).origin));

    mount.origin = "anon_app_1";
    const named = try forMount(std.testing.io, a, mount);
    defer named.deinit();
    const member = try named.make("amqp-0");
    defer member.deinit();
    try std.testing.expectEqualStrings("anon_app_1", getSelf(member.client.ptr).origin);

    try std.testing.checkAllAllocationFailures(a, makeFactory, .{mount});
}
