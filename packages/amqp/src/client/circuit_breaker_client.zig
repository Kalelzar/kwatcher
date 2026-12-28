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
const meta = @import("klib").meta;

const schema = @import("kw-core").schema;

const log = std.log.scoped(.circuit_breaker_client);

const Client = @import("client.zig");
const ChannelOpts = Client.ChannelOpts;
const BindOpts = Client.BindOpts;
const Response = Client.Response;

const CircuitBreakingClient = @This();

pub const State = enum {
    closed, // Using main client
    open, // Using fallback client
    half_open, // Testing if main is back
};

/// FIXME: This should be exposed in the driver config
const Config = struct {
    failure_threshold: u32 = 3,
    recovery_timeout_ms: u64 = 30000, // 30 seconds
    half_open_max_calls: u32 = 3,
};

id: []const u8,
allocator: std.mem.Allocator,
main_client: Client,
fallback_client: Client,
state: State = .closed,
failure_count: u32 = 0,
last_failure_time: i64 = 0,
half_open_successes: u32 = 0,
config: Config,
/// FIXME: I don't think we need this. Clients are never used in multiple threads.
mutex: std.Io.Mutex = .init,
io: std.Io,

pub fn init(
    io: std.Io,
    allocator: std.mem.Allocator,
    main_client: Client,
    fallback_client: Client,
    config: Config,
) !CircuitBreakingClient {
    var nonce: u64 = undefined;
    io.random(std.mem.asBytes(&nonce));
    return .{
        .allocator = allocator,
        .io = io,
        .id = try allocator.print("cb_{x}", .{nonce}),
        .main_client = main_client,
        .fallback_client = fallback_client,
        .config = config,
    };
}

pub fn deinit(self: *CircuitBreakingClient) void {
    self.allocator.free(self.id);
}

pub fn currentState(self: *CircuitBreakingClient) State {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    return self.state;
}

fn getCurrentClient(self: *CircuitBreakingClient) Client {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);

    switch (self.state) {
        .closed, .half_open => return self.main_client,
        .open => {
            // Check if we should try half-open
            const now = std.Io.Clock.real.now(self.io).toMilliseconds();
            if (now - self.last_failure_time > self.config.recovery_timeout_ms) {
                self.state = .half_open;
                self.half_open_successes = 0;
                log.debug("=> half-open", .{});
                return self.main_client;
            }
            return self.fallback_client;
        },
    }
}

fn recordSuccess(self: *CircuitBreakingClient) !void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);

    switch (self.state) {
        .closed => {
            self.failure_count = 0;
        },
        .half_open => {
            self.half_open_successes += 1;
            if (self.half_open_successes >= self.config.half_open_max_calls) {
                self.state = .closed;
                try self.fallback_client.disconnect();
                self.failure_count = 0;
                log.info("Client recovered", .{});
            }
        },
        .open => {}, // Success on fallback doesn't change state
    }
}

/// Connectivity errors count toward tripping the breaker and are safe to
/// forward to the fallback; application errors are neither.
fn isConnectivityError(err: anyerror) bool {
    return switch (err) {
        error.Disconnected => true,
        else => false,
    };
}

fn recordFailure(self: *CircuitBreakingClient, err: anyerror) !void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);

    // A connectivity error is the breaker's to handle (it counts it and
    // falls back), so it is a warning; any other is passed on unhandled.
    if (!isConnectivityError(err)) {
        log.err("Error {t}", .{err});
        return;
    }
    log.warn("Error {t}", .{err});

    self.last_failure_time = std.Io.Clock.real.now(self.io).toMilliseconds();

    switch (self.state) {
        .closed => {
            self.failure_count += 1;
            if (self.failure_count >= self.config.failure_threshold) {
                self.state = .open;
                log.warn("Switching to fallback.", .{});
                try self.fallback_client.connect();
            }
        },
        .half_open => {
            self.state = .open;
            self.failure_count = self.config.failure_threshold;
            log.debug("Client is still failing.", .{});
        },
        .open => {}, // Already open
    }
}

// Wrapper to execute operations with circuit breaker logic
fn executeWithCircuitBreaker(
    self: *CircuitBreakingClient,
    comptime op: anytype,
    args: anytype,
) meta.Return(op) {
    const client_instance = self.getCurrentClient();

    const result = @call(.auto, op, .{client_instance} ++ args);

    // Handle success/failure based on return type
    if (@typeInfo(@TypeOf(result)) == .error_union) {
        if (result) |success| {
            try self.recordSuccess();
            return success;
        } else |err| {
            try self.recordFailure(err);

            // We are not dropping any actions.
            if (isConnectivityError(err) and client_instance.ptr == self.main_client.ptr) {
                log.debug("Retrying operation on fallback client", .{});
                return @call(.auto, op, .{self.fallback_client} ++ args);
            }

            return err;
        }
    } else {
        try self.recordSuccess();
        return result;
    }
}

// Client interface implementation
fn getSelf(ptr: *anyopaque) *CircuitBreakingClient {
    return @ptrCast(@alignCast(ptr));
}

fn getId(ptr: *anyopaque) []const u8 {
    const self = getSelf(ptr);
    return self.id;
}

pub fn connect(ptr: *anyopaque) anyerror!void {
    const self = getSelf(ptr);

    const current = self.getCurrentClient();
    if (current.ptr != self.main_client.ptr) {
        return current.connect();
    }
    // Try main first
    self.main_client.connect() catch |err| {
        try self.recordFailure(err);
        log.warn("Connection failed, using fallback", .{});
        return self.fallback_client.connect();
    };
    try self.recordSuccess();
}

fn disconnect(ptr: *anyopaque) anyerror!void {
    const self = getSelf(ptr);

    self.main_client.disconnect() catch {};
    self.fallback_client.disconnect() catch {};
}

fn openChannel(ptr: *anyopaque, name: []const u8) anyerror!void {
    const self = getSelf(ptr);
    return self.executeWithCircuitBreaker(Client.openChannel, .{name});
}

fn closeChannel(ptr: *anyopaque, name: []const u8) anyerror!void {
    const self = getSelf(ptr);
    return self.executeWithCircuitBreaker(Client.closeChannel, .{name});
}

fn declareEphemeralQueue(ptr: *anyopaque) anyerror![]const u8 {
    const self = getSelf(ptr);
    return self.executeWithCircuitBreaker(Client.declareEphemeralQueue, .{});
}

fn declareDurableQueue(ptr: *anyopaque, queue: []const u8) anyerror![]const u8 {
    const self = getSelf(ptr);
    return self.executeWithCircuitBreaker(Client.declareDurableQueue, .{queue});
}

fn bind(
    ptr: *anyopaque,
    queue: ?[]const u8,
    route: []const u8,
    exchange: []const u8,
    opts: BindOpts,
) anyerror![]const u8 {
    const self = getSelf(ptr);
    return self.executeWithCircuitBreaker(Client.bind, .{ queue, route, exchange, opts });
}

fn unbind(
    ptr: *anyopaque,
    consumer_tag: []const u8,
    opts: ChannelOpts,
) anyerror!void {
    const self = getSelf(ptr);
    return self.executeWithCircuitBreaker(Client.unbind, .{ consumer_tag, opts });
}

fn consume(ptr: *anyopaque, timeout_ns: i64) anyerror!?Response {
    const self = getSelf(ptr);
    return self.executeWithCircuitBreaker(Client.consume, .{timeout_ns});
}

fn getReturns(ptr: *anyopaque, timeout_ns: i64) anyerror!?Client.ReturnedMessage {
    const self = getSelf(ptr);
    return self.executeWithCircuitBreaker(Client.getReturns, .{timeout_ns});
}

fn publish(
    ptr: *anyopaque,
    message: schema.SendMessage,
    opts: ChannelOpts,
) anyerror!void {
    const self = getSelf(ptr);
    return self.executeWithCircuitBreaker(Client.publish, .{ message, opts });
}

fn ack(
    ptr: *anyopaque,
    delivery_tag: u64,
    opts: ChannelOpts,
) anyerror!void {
    const self = getSelf(ptr);
    return self.executeWithCircuitBreaker(Client.ack, .{ delivery_tag, opts });
}

fn reject(
    ptr: *anyopaque,
    delivery_tag: u64,
    requeue: bool,
    opts: ChannelOpts,
) anyerror!void {
    const self = getSelf(ptr);
    return self.executeWithCircuitBreaker(Client.reject, .{ delivery_tag, requeue, opts });
}

fn reset(ptr: *anyopaque) void {
    const self = getSelf(ptr);
    self.getCurrentClient().reset();
}

/// The main client's: the fallback has none.
fn connection(ptr: *anyopaque) ?u64 {
    return getSelf(ptr).main_client.connection();
}

pub fn client(self: *CircuitBreakingClient) Client {
    return .{
        .vtable = &.{
            .connection = connection,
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
