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

//! The KWSPEC test client of AMQP (design §8.1, §9.1): a `Client` that
//! plays its calls to a test harness as KWRC v4 records instead of talking
//! to a broker. A mount's pool gets these from the factory `forMount` makes
//! (`base_client.zig` picks it in a `-Dtest-client` build), so the circuit
//! breaker and the durable fallback above them run as in production.
//!
//! ## The fds
//!
//! As for every test client (kw-core `src/utils/KWRC.md`, "Test clients"):
//! the harness names the mount's fd pair in the SUT's environment,
//! `KW_TEST_CLIENT_<KEY>=<read>,<write>`, `<KEY>` the mount's driver key
//! upper-cased. The mount's clients share it. A mount without the variable
//! fails to make its pool (`error.TestClientFdsMissing`); a malformed value
//! is `error.InvalidTestClientFds`.
//!
//! ## The records
//!
//! Each direction is one KWRC v4 recording naming the driver `amqp`, with
//! `recording/ops.zig`'s ops (`recording/test_records.zig` has the layouts).
//!
//! - The calls a broker answers (`open_channel`, `close_channel`,
//!   `declare_ephemeral_queue`, `declare_durable_queue`, `bind`, `unbind`,
//!   `publish`) each write their record and wait for the harness's answer,
//!   which names the record's span and carries its correlation id: `ack`
//!   (done; for a publish, a publisher confirm), `error` (failed), or for a
//!   publish `return` (it went out but was unroutable: the message comes
//!   back as `basic.return`, from `getReturns` or `consume` of the client
//!   that published it, as a broker returns it on the publisher's
//!   connection). A `return` that answers no waiting publish (another
//!   call's, or one that timed out) is logged and dropped.
//! - Connecting writes `open_channel` for each channel the real client
//!   opens as it connects (`__rpc`, `__publish`, `__consume`), so the
//!   harness can refuse a connection. Disconnecting writes nothing.
//! - `ack` and `nack` (a consumer's `basic.ack`/`basic.reject`) are not
//!   answered. Each carries the correlation id of the `deliver` it settles
//!   (the client's that consumed it).
//! - The harness's `deliver` records wait for `consume` on a client that
//!   has bound their consumer tag. A message received from a `deliver` or
//!   a `return` carries the record's correlation id as its `trace`, which
//!   the driver admits its event under, whatever the message's own
//!   `correlation_id` property says.
//! - An `error` record fails the call as the real client fails: `refused`
//!   and `timeout` with `error.Disconnected`, leaving the client
//!   disconnected (its next call reconnects); `other` (the broker closed
//!   the channel) with `error.ChannelClosed`. No answer within the mount's
//!   `config.timeout` is `error.Disconnected` too. The circuit breaker
//!   counts `error.Disconnected`, as it does a broker's failure.
//! - A record's correlation id is the one the caller passed
//!   (`ChannelOpts.correlation`), or for a call made outside any event, a
//!   new trace rooted at the op (`amqp:test_client:<op>`). Answers pair with
//!   calls by correlation id and span; an answer for no waiting call is
//!   logged and dropped.
//! - When the harness's stream ends, every waiting and later call fails with
//!   `error.TestHarnessClosed` (a torn or corrupt record: the reader's
//!   error). A write to the harness that fails does the same.

const std = @import("std");
const builtin = @import("builtin");
const core = @import("kw-core");
const schema = core.schema;
const CorrelationID = core.event.CorrelationID;
const BaseConfig = core.config.BaseConfig;

const Client = @import("client.zig");
const factory_mod = @import("factory.zig");
const records = @import("../recording/test_records.zig");

const File = std.Io.File;
const log = std.log.scoped(.amqp_test_client);

/// The environment variable naming a mount's fds is this prefix and the
/// mount's driver key, upper-cased.
pub const env_prefix = "KW_TEST_CLIENT_";

/// The environment variable naming the fds of the mount `key`, in `buf`.
pub fn envName(buf: []u8, key: []const u8) error{NameTooLong}![]const u8 {
    const len = env_prefix.len + key.len;
    if (len > buf.len) return error.NameTooLong;
    @memcpy(buf[0..env_prefix.len], env_prefix);
    for (key, buf[env_prefix.len..len]) |c, *o| o.* = std.ascii.toUpper(c);
    return buf[0..len];
}

/// The files of `<read>,<write>`: `[0]` is read, `[1]` written.
pub fn parseFds(text: []const u8) error{InvalidTestClientFds}![2]File {
    const comma = std.mem.findScalar(u8, text, ',') orelse return error.InvalidTestClientFds;
    return .{ try fileOf(text[0..comma]), try fileOf(text[comma + 1 ..]) };
}

fn fileOf(text: []const u8) error{InvalidTestClientFds}!File {
    const n = std.fmt.parseInt(usize, std.mem.trim(u8, text, " "), 10) catch return error.InvalidTestClientFds;
    const handle: File.Handle = if (builtin.os.tag == .windows) handle: {
        if (n == 0) return error.InvalidTestClientFds;
        break :handle @ptrFromInt(n);
    } else std.math.cast(File.Handle, n) orelse return error.InvalidTestClientFds;
    return .{ .handle = handle, .flags = .{ .nonblocking = false } };
}

/// The factory of a mount's test clients, on the fds the harness named for
/// it in the environment (see the top of this file). `amqp_client.zig`'s
/// `forMount` has the same type; `base_client.zig` picks between them.
pub fn forMount(io: std.Io, allocator: std.mem.Allocator, mount: factory_mod.Mount) anyerror!factory_mod.Factory {
    var buf: [128]u8 = undefined;
    const name = try envName(&buf, mount.key);
    const value = mount.environ.get(name) orelse {
        log.warn("test client: mount '{s}' has no harness fds: {s}=<read>,<write> is not set", .{ mount.key, name });
        return error.TestClientFdsMissing;
    };
    const files = try parseFds(value);
    const peer = try Peer.create(io, allocator, files[0], files[1], timeoutOf(mount.configuration));
    return peer.factory();
}

/// The mount's `config.timeout` in nanoseconds; 0 waits forever.
fn timeoutOf(conf: *const BaseConfig) u64 {
    const t = conf.config.timeout;
    const seconds: u64 = @intCast(@max(0, t.seconds));
    const micros: u64 = @intCast(@max(0, t.microseconds));
    return seconds * std.time.ns_per_s + micros * std.time.ns_per_us;
}

/// The channels the real client opens as it connects.
const connect_channels = [_][]const u8{ "__rpc", "__publish", "__consume" };

/// A correlation id as wide as core's `CorrelationID` encodes it.
const IdBytes = @typeInfo(@TypeOf(CorrelationID.toBytes)).@"fn".return_type.?;

/// The span an answer to a record carrying `correlation` names: its
/// `span_id` as core's `CorrelationID` reads it, 0 for an id of a width it
/// doesn't.
pub fn spanOf(correlation: []const u8) u64 {
    if (correlation.len != @sizeOf(IdBytes)) return 0;
    return CorrelationID.fromBytes(correlation[0..@sizeOf(IdBytes)].*).span_id;
}

/// The trace a received message gets from its record's correlation id:
/// the id as core's `CorrelationID` reads it, unset for an id of a width
/// it doesn't.
fn traceOf(correlation: []const u8) CorrelationID {
    if (correlation.len != @sizeOf(IdBytes)) return .unset;
    return CorrelationID.fromBytes(correlation[0..@sizeOf(IdBytes)].*);
}

/// The correlation id a record carries: the caller's, or for a call made
/// outside any event, a new trace rooted at the op, in `buf`.
fn causeOf(io: std.Io, given: []const u8, comptime op: records.Ops, buf: *IdBytes) []const u8 {
    if (given.len > 0) return given;
    const op_id = comptime CorrelationID.hash("amqp:test_client:" ++ @tagName(op));
    buf.* = CorrelationID.newRoot(io, 0, op_id).toBytes();
    return buf;
}

/// How the harness answered a call.
const Answer = union(enum) {
    ack,
    /// A publish came back as a `return` (queued for `getReturns`).
    returned,
    failed: records.ErrorKind,
};

/// One call waiting for its answer.
const Call = struct {
    /// The client making it: a `return` answering it goes to its queue.
    owner: *TestClient,
    /// The correlation id its record carries, which its answer carries too:
    /// spans of different traces can be equal.
    correlation: []const u8,
    span: u64,
    answer: ?Answer = null,

    fn takes(call: *const Call, correlation: []const u8, span: u64) bool {
        return call.answer == null and call.span == span and std.mem.eql(u8, call.correlation, correlation);
    }
};

/// A delivered message no client consumed yet, and the correlation id of
/// its `deliver` record (owned), which its `ack` or `nack` carries.
const Delivery = struct {
    message: Client.MessageResponse,
    correlation: []u8,
};

/// One mount's end of the harness's fd pair, shared by every client of its
/// pool: one writer, one reader, the calls waiting for their answers and
/// the messages waiting to be consumed.
const Peer = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    input: File,
    output: File,
    out_writer: File.Writer,
    out_buffer: [4096]u8,
    recorder: records.Recorder,
    stream: records.RecordStream,
    /// `readAnswers`, until `destroy` cancels it or the stream ends.
    reading: std.Io.Future(void),
    /// How long a call waits for its answer; 0 is forever.
    timeout_ns: u64,
    /// Guards the recorder and its writer.
    write_mutex: std.Io.Mutex = .init,
    /// Guards everything below.
    mutex: std.Io.Mutex = .init,
    /// Broadcast when a call gets its answer, a message arrives, or the
    /// harness is gone.
    changed: std.Io.Condition = .init,
    /// The calls waiting for their answers, oldest first.
    waiting: std.ArrayList(*Call) = .empty,
    /// Delivered messages no client consumed yet, oldest first.
    deliveries: std.ArrayList(Delivery) = .empty,
    /// The ephemeral queues named so far.
    queues: u64 = 0,
    /// Why the harness can't be reached any more: every waiting and later
    /// call fails with it.
    gone: ?anyerror = null,

    /// Takes over `input` (the harness's records) and `output` (this
    /// side's): they are closed by `destroy`, or here when this fails.
    /// `allocator` must be thread-safe. Writes the recording's header and
    /// starts the task that reads the harness's records.
    fn create(io: std.Io, allocator: std.mem.Allocator, input: File, output: File, timeout_ns: u64) !*Peer {
        errdefer {
            input.close(io);
            output.close(io);
        }
        const peer = try allocator.create(Peer);
        errdefer allocator.destroy(peer);
        peer.* = .{
            .io = io,
            .allocator = allocator,
            .input = input,
            .output = output,
            .out_writer = undefined,
            .out_buffer = undefined,
            .recorder = undefined,
            .stream = undefined,
            .reading = undefined,
            .timeout_ns = timeout_ns,
        };
        peer.out_writer = output.writerStreaming(io, &peer.out_buffer);
        peer.recorder = try records.Recorder.init(io, allocator, &peer.out_writer.interface, records.driver_name);
        errdefer peer.recorder.deinit();
        try peer.out_writer.interface.flush();
        peer.stream.init(io, input);
        peer.reading = try io.concurrent(readAnswers, .{peer});
        return peer;
    }

    /// Stops reading and closes both fds. Every client is destroyed and no
    /// call is in flight.
    fn destroy(peer: *Peer) void {
        const io = peer.io;
        const allocator = peer.allocator;
        peer.reading.cancel(io);
        peer.input.close(io);
        peer.output.close(io);
        peer.recorder.deinit();
        std.debug.assert(peer.waiting.items.len == 0);
        peer.waiting.deinit(allocator);
        for (peer.deliveries.items) |*d| {
            d.message.deinit();
            allocator.free(d.correlation);
        }
        peer.deliveries.deinit(allocator);
        allocator.destroy(peer);
    }

    fn factory(peer: *Peer) factory_mod.Factory {
        return .{ .ptr = peer, .vtable = &.{ .make = make, .deinit = destroyFactory } };
    }

    fn destroyFactory(ptr: *anyopaque) void {
        const peer: *Peer = @ptrCast(@alignCast(ptr));
        peer.destroy();
    }

    fn make(ptr: *anyopaque, name: []const u8) anyerror!factory_mod.Member {
        const peer: *Peer = @ptrCast(@alignCast(ptr));
        const tc = try TestClient.create(peer, name);
        return .{ .client = tc.client(), .connected = TestClient.isConnected, .destroy = TestClient.destroy };
    }

    /// Writes `record` for `owner`, then waits for the answer to it.
    fn call(peer: *Peer, owner: *TestClient, id: []const u8, record: records.Record) !Answer {
        const io = peer.io;
        const deadline: std.Io.Timeout = if (peer.timeout_ns == 0) .none else (std.Io.Timeout{ .duration = .{
            .raw = .fromNanoseconds(@intCast(peer.timeout_ns)),
            .clock = .awake,
        } }).toDeadline(io);

        // Waiting before the record goes out, so no answer is missed.
        var waiter: Call = .{ .owner = owner, .correlation = id, .span = spanOf(id) };
        {
            try peer.mutex.lock(io);
            defer peer.mutex.unlock(io);
            if (peer.gone) |e| return e;
            try peer.waiting.append(peer.allocator, &waiter);
        }
        defer peer.forget(&waiter);

        try peer.send(id, record);

        try peer.mutex.lock(io);
        defer peer.mutex.unlock(io);
        while (waiter.answer == null) {
            if (peer.gone) |e| return e;
            peer.changed.waitTimeout(io, &peer.mutex, deadline) catch |e| switch (e) {
                error.Timeout => if (waiter.answer == null) return error.Timeout,
                error.Canceled => return e,
            };
        }
        return waiter.answer.?;
    }

    /// Takes `waiter` off the waiting list.
    fn forget(peer: *Peer, waiter: *Call) void {
        peer.mutex.lockUncancelable(peer.io);
        defer peer.mutex.unlock(peer.io);
        for (peer.waiting.items, 0..) |c, i| if (c == waiter) {
            _ = peer.waiting.orderedRemove(i);
            break;
        };
    }

    /// Writes one record and flushes it. A failed write means the harness
    /// is gone.
    fn send(peer: *Peer, id: []const u8, record: records.Record) !void {
        const failed: anyerror = failed: {
            try peer.write_mutex.lock(peer.io);
            defer peer.write_mutex.unlock(peer.io);
            records.write(&peer.recorder, id, record) catch |e| switch (e) {
                error.WriteFailed => break :failed peer.out_writer.err orelse e,
                // Nothing of the record was written (`Recorder.end`).
                else => return e,
            };
            peer.out_writer.interface.flush() catch |e| break :failed peer.out_writer.err orelse e;
            return;
        };
        log.err("test client: writing to the harness failed ({t}); every call fails from now on", .{failed});
        peer.end(error.TestHarnessClosed);
        return error.TestHarnessClosed;
    }

    fn end(peer: *Peer, err: anyerror) void {
        peer.mutex.lockUncancelable(peer.io);
        defer peer.mutex.unlock(peer.io);
        if (peer.gone == null) peer.gone = err;
        peer.changed.broadcast(peer.io);
    }

    /// `client`'s next returned message, or with `deliveries`, its next
    /// returned or delivered one (delivered to a consumer tag it has
    /// bound); waits up to `timeout_ns` for one. Null when none came.
    fn take(peer: *Peer, client: *TestClient, deliveries: bool, timeout_ns: i64) !?Client.Response {
        const io = peer.io;
        const deadline: std.Io.Timeout = if (timeout_ns <= 0) .none else (std.Io.Timeout{ .duration = .{
            .raw = .fromNanoseconds(timeout_ns),
            .clock = .awake,
        } }).toDeadline(io);
        try peer.mutex.lock(io);
        defer peer.mutex.unlock(io);
        while (true) {
            if (client.returns.items.len > 0) return .{ .returned = client.returns.orderedRemove(0) };
            if (deliveries) for (peer.deliveries.items, 0..) |d, i| {
                if (!client.bindings.contains(d.message.consumer_tag)) continue;
                // The client settles it: its ack or nack carries the
                // deliver's correlation id.
                try client.delivered.ensureUnusedCapacity(peer.allocator, 1);
                const taken = peer.deliveries.orderedRemove(i);
                const gop = client.delivered.getOrPutAssumeCapacity(taken.message.delivery_tag);
                if (gop.found_existing) peer.allocator.free(gop.value_ptr.*);
                gop.value_ptr.* = taken.correlation;
                return .{ .incoming = taken.message };
            };
            if (peer.gone) |e| return e;
            if (timeout_ns <= 0) return null;
            peer.changed.waitTimeout(io, &peer.mutex, deadline) catch |e| switch (e) {
                error.Timeout => return null,
                error.Canceled => return e,
            };
        }
    }

    /// The reading task: hands each answer to its call and queues each
    /// message until the stream ends or breaks, then fails every waiting and
    /// later call.
    fn readAnswers(peer: *Peer) void {
        const err = peer.readUntilEnd();
        switch (err) {
            error.TestHarnessClosed, error.Canceled => {},
            else => log.err("test client: reading the harness's records failed: {t}", .{err}),
        }
        peer.end(err);
    }

    fn readUntilEnd(peer: *Peer) anyerror {
        peer.stream.header(peer.allocator) catch |e| return e;
        while (true) {
            const frame = (peer.stream.next(peer.allocator) catch |e| return e) orelse return error.TestHarnessClosed;
            const received = (records.Received.parse(peer.allocator, frame) catch |e| return e) orelse continue;
            defer received.deinit(peer.allocator);
            peer.receive(received.entry) catch |e| return e;
        }
    }

    fn receive(peer: *Peer, entry: records.Entry) !void {
        const allocator = peer.allocator;
        switch (entry.record) {
            .ack => |a| peer.answer(entry.correlation, a.tag, .ack),
            .@"error" => |f| peer.answer(entry.correlation, f.span, .{ .failed = f.kind }),
            .@"return" => |r| {
                var returned: Client.ReturnedMessage = .{
                    .allocator = allocator,
                    .exchange = try allocator.dupe(u8, r.exchange),
                    .routing_key = undefined,
                    .message = .{ .basic_properties = .{}, .body = &.{} },
                    .trace = traceOf(entry.correlation),
                };
                errdefer allocator.free(returned.exchange);
                returned.routing_key = try allocator.dupe(u8, r.routing_key);
                errdefer allocator.free(returned.routing_key);
                returned.message.body = try allocator.dupe(u8, r.body);
                errdefer allocator.free(returned.message.body);
                returned.message.basic_properties = try propertiesOf(allocator, r.properties);
                errdefer returned.message.basic_properties.deinit(allocator);

                peer.mutex.lockUncancelable(peer.io);
                defer peer.mutex.unlock(peer.io);
                const waiter = peer.waiterFor(entry.correlation, r.span) orelse {
                    log.warn("test client: a return for span {x} that no call waits for: dropped", .{r.span});
                    returned.deinit();
                    return;
                };
                // The publishing client's, as a broker returns a message on
                // the publisher's connection; queued before the publish
                // returns, so the driver's `getReturns` right after it
                // finds it.
                try waiter.owner.returns.append(allocator, returned);
                waiter.answer = .returned;
                peer.changed.broadcast(peer.io);
            },
            .deliver => |d| {
                var message: Client.MessageResponse = .{
                    .allocator = allocator,
                    .consumer_tag = try allocator.dupe(u8, d.consumer_tag),
                    .delivery_tag = d.delivery_tag,
                    .redelivered = d.redelivered,
                    .exchange = &.{},
                    .routing_key = &.{},
                    .message = .{ .basic_properties = .{}, .body = &.{} },
                    .trace = traceOf(entry.correlation),
                };
                errdefer message.deinit();
                message.exchange = try allocator.dupe(u8, d.exchange);
                message.routing_key = try allocator.dupe(u8, d.routing_key);
                message.message.body = try allocator.dupe(u8, d.body);
                message.message.basic_properties = try propertiesOf(allocator, d.properties);
                const correlation = try allocator.dupe(u8, entry.correlation);
                errdefer allocator.free(correlation);

                peer.mutex.lockUncancelable(peer.io);
                defer peer.mutex.unlock(peer.io);
                try peer.deliveries.append(allocator, .{ .message = message, .correlation = correlation });
                peer.changed.broadcast(peer.io);
            },
            else => log.warn("test client: the harness sent a {t} record; it sends only deliver, return, error and ack", .{entry.record.op()}),
        }
    }

    fn answer(peer: *Peer, correlation: []const u8, span: u64, a: Answer) void {
        peer.mutex.lockUncancelable(peer.io);
        defer peer.mutex.unlock(peer.io);
        const waiter = peer.waiterFor(correlation, span) orelse {
            log.warn("test client: an answer for span {x} that no call waits for: dropped", .{span});
            return;
        };
        waiter.answer = a;
        peer.changed.broadcast(peer.io);
    }

    /// The waiting call an answer naming `correlation` and `span` answers.
    fn waiterFor(peer: *Peer, correlation: []const u8, span: u64) ?*Call {
        for (peer.waiting.items) |c| {
            if (c.takes(correlation, span)) return c;
        }
        return null;
    }
};

/// A message's properties as `Client.Properties`, allocated.
fn propertiesOf(allocator: std.mem.Allocator, p: records.Properties) !Client.Properties {
    var props: Client.Properties = .{};
    errdefer props.deinit(allocator);
    if (p.reply_to) |v| props.reply_to = try allocator.dupe(u8, v);
    if (p.correlation_id) |v| props.correlation_id = try allocator.dupe(u8, v);
    if (p.content_type) |v| props.content_type = try allocator.dupe(u8, v);
    for (p.headers) |h| {
        const name = try allocator.dupe(u8, h.name);
        errdefer allocator.free(name);
        const value = try allocator.dupe(u8, h.value);
        errdefer allocator.free(value);
        const gop = try props.headers.getOrPut(allocator, name);
        if (gop.found_existing) {
            allocator.free(name);
            allocator.free(gop.value_ptr.*);
        }
        gop.value_ptr.* = value;
    }
    return props;
}

var last_connection: std.atomic.Value(u64) = .init(0);

/// One client of a mount's pool: its own connection state and consumers,
/// on the mount's shared `Peer`. Used by one thread at a time (the lease's
/// holder).
const TestClient = struct {
    peer: *Peer,
    name: []u8,
    id: []u8,
    connected: bool = false,
    /// See `Client.connection`: never reused in a process, as the real one.
    number: u64 = 0,
    /// The consumer tags bound on this client, owned.
    bindings: std.StringHashMapUnmanaged(void) = .empty,
    /// The names of the ephemeral queues it declared, owned.
    queues: std.ArrayList([]u8) = .empty,
    /// Its publishes the harness returned, not yet taken, oldest first.
    /// Guarded by the peer's mutex: the peer's reading task adds to it.
    returns: std.ArrayList(Client.ReturnedMessage) = .empty,
    /// The correlation id of each delivery it consumed and didn't ack or
    /// reject yet, by delivery tag, owned: the `ack` or `nack` carries it.
    delivered: std.AutoHashMapUnmanaged(u64, []u8) = .empty,

    fn create(peer: *Peer, name: []const u8) !*TestClient {
        const allocator = peer.allocator;
        const self = try allocator.create(TestClient);
        errdefer allocator.destroy(self);
        const own_name = try allocator.dupe(u8, name);
        errdefer allocator.free(own_name);
        var nonce: u64 = undefined;
        peer.io.random(std.mem.asBytes(&nonce));
        self.* = .{ .peer = peer, .name = own_name, .id = try allocator.print("tc_{s}_{x}", .{ name, nonce }) };
        return self;
    }

    fn of(ptr: *anyopaque) *TestClient {
        return @ptrCast(@alignCast(ptr));
    }

    fn isConnected(ptr: *anyopaque) bool {
        return of(ptr).connected;
    }

    fn destroy(ptr: *anyopaque) void {
        const self = of(ptr);
        const allocator = self.peer.allocator;
        self.dropConnection();
        self.bindings.deinit(allocator);
        for (self.queues.items) |q| allocator.free(q);
        self.queues.deinit(allocator);
        for (self.returns.items) |*r| r.deinit();
        self.returns.deinit(allocator);
        var it = self.delivered.valueIterator();
        while (it.next()) |c| allocator.free(c.*);
        self.delivered.deinit(allocator);
        allocator.free(self.id);
        allocator.free(self.name);
        allocator.destroy(self);
    }

    /// As the real client loses its connection: its consumers go with it.
    fn dropConnection(self: *TestClient) void {
        self.connected = false;
        // The deliveries it didn't settle are the harness's again.
        var open = self.delivered.valueIterator();
        while (open.next()) |c| self.peer.allocator.free(c.*);
        self.delivered.clearRetainingCapacity();
        var it = self.bindings.keyIterator();
        while (it.next()) |k| self.peer.allocator.free(k.*);
        self.bindings.clearRetainingCapacity();
    }

    /// Writes `record` and waits for its answer; fails as the real client
    /// fails (see the top of this file).
    fn request(self: *TestClient, given: []const u8, comptime op: records.Ops, record: records.Record) !void {
        var buf: IdBytes = undefined;
        const id = causeOf(self.peer.io, given, op, &buf);
        const answer = self.peer.call(self, id, record) catch |e| switch (e) {
            error.Timeout => {
                log.warn("test client '{s}': no answer to {t} in time", .{ self.name, op });
                self.dropConnection();
                return error.Disconnected;
            },
            else => return e,
        };
        switch (answer) {
            .ack, .returned => {},
            .failed => |kind| switch (kind) {
                .refused, .timeout => {
                    log.warn("test client '{s}': the harness failed {t} ({t})", .{ self.name, op, kind });
                    self.dropConnection();
                    return error.Disconnected;
                },
                .other => return error.ChannelClosed,
            },
        }
    }

    /// Writes `record` without waiting: `ack` and `nack`.
    fn tell(self: *TestClient, given: []const u8, tag: u64, comptime op: records.Ops, record: records.Record) !void {
        const delivered = self.delivered.fetchRemove(tag);
        defer if (delivered) |d| self.peer.allocator.free(d.value);
        var buf: IdBytes = undefined;
        const id = causeOf(self.peer.io, if (given.len > 0) given else if (delivered) |d| d.value else "", op, &buf);
        try self.peer.send(id, record);
    }

    fn ensureConnected(self: *TestClient) !void {
        if (!self.connected) try connect(self);
    }

    fn connect(ptr: *anyopaque) anyerror!void {
        const self = of(ptr);
        if (self.connected) self.dropConnection();
        for (connect_channels) |channel| {
            try self.request("", .open_channel, .{ .open_channel = channel });
        }
        self.number = last_connection.fetchAdd(1, .monotonic) + 1;
        self.connected = true;
    }

    fn disconnect(ptr: *anyopaque) anyerror!void {
        of(ptr).dropConnection();
    }

    fn openChannel(ptr: *anyopaque, name: []const u8) anyerror!void {
        const self = of(ptr);
        try self.ensureConnected();
        try self.request("", .open_channel, .{ .open_channel = name });
    }

    fn closeChannel(ptr: *anyopaque, name: []const u8) anyerror!void {
        const self = of(ptr);
        try self.ensureConnected();
        try self.request("", .close_channel, .{ .close_channel = name });
    }

    fn declareEphemeralQueue(ptr: *anyopaque) anyerror![]const u8 {
        const self = of(ptr);
        const allocator = self.peer.allocator;
        try self.ensureConnected();
        const n = @atomicRmw(u64, &self.peer.queues, .Add, 1, .monotonic);
        const queue = try allocator.print("amq.gen-{s}-{d}", .{ self.name, n });
        errdefer allocator.free(queue);
        try self.request("", .declare_ephemeral_queue, .{ .declare_ephemeral_queue = queue });
        try self.queues.append(allocator, queue);
        return queue;
    }

    fn declareDurableQueue(ptr: *anyopaque, queue: []const u8) anyerror![]const u8 {
        const self = of(ptr);
        try self.ensureConnected();
        try self.request("", .declare_durable_queue, .{ .declare_durable_queue = queue });
        return queue;
    }

    fn bind(ptr: *anyopaque, queue: ?[]const u8, route: []const u8, exchange: []const u8, opts: Client.BindOpts) anyerror![]const u8 {
        const self = of(ptr);
        const allocator = self.peer.allocator;
        try self.ensureConnected();
        const tag = if (opts.consumer_tag) |t|
            try allocator.dupe(u8, t)
        else
            try allocator.print("{s}-{s}.{s}.{s}-{s}", .{ self.name, queue orelse "amq.gen", route, exchange, opts.channel_name orelse "__consume" });
        errdefer allocator.free(tag);
        try self.request(opts.correlation, .bind, .{ .bind = .{
            .queue = queue,
            .routing_key = route,
            .exchange = exchange,
            .channel = opts.channel_name,
            .consumer_tag = tag,
        } });
        const gop = try self.bindings.getOrPut(allocator, tag);
        if (gop.found_existing) {
            allocator.free(tag);
        }
        return gop.key_ptr.*;
    }

    fn unbind(ptr: *anyopaque, consumer_tag: []const u8, opts: Client.ChannelOpts) anyerror!void {
        const self = of(ptr);
        try self.ensureConnected();
        if (!self.bindings.contains(consumer_tag)) return error.NotAConsumer;
        try self.request(opts.correlation, .unbind, .{ .unbind = .{ .consumer_tag = consumer_tag, .channel = opts.channel_name } });
        const kv = self.bindings.fetchRemove(consumer_tag).?;
        self.peer.allocator.free(kv.key);
    }

    fn consume(ptr: *anyopaque, timeout_ns: i64) anyerror!?Client.Response {
        const self = of(ptr);
        try self.ensureConnected();
        var taken = try self.peer.take(self, true, timeout_ns) orelse return null;
        if (taken == .incoming) taken.incoming.connection = self.number;
        return taken;
    }

    fn connection(ptr: *anyopaque) ?u64 {
        const self = of(ptr);
        return if (self.connected) self.number else null;
    }

    fn outdated(self: *TestClient, opts: Client.ChannelOpts) bool {
        const wanted = opts.connection orelse return false;
        return !self.connected or self.number != wanted;
    }

    fn getReturns(ptr: *anyopaque, timeout_ns: i64) anyerror!?Client.ReturnedMessage {
        const self = of(ptr);
        try self.ensureConnected();
        const taken = try self.peer.take(self, false, timeout_ns) orelse return null;
        return taken.returned;
    }

    fn publish(ptr: *anyopaque, message: schema.SendMessage, opts: Client.ChannelOpts) anyerror!void {
        const self = of(ptr);
        try self.ensureConnected();
        const o = message.options;
        try self.request(opts.correlation, .publish, .{ .publish = .{
            .channel = opts.channel_name,
            .body = message.body,
            .routing_key = o.routing_key,
            .exchange = o.exchange,
            .reply_to = o.reply_to,
            .correlation_id = o.correlation_id,
            .expiration = o.expiration,
            .publisher_key = o.publisher_key,
            .content_type = o.content_type,
            .replay = o.replay,
        } });
    }

    /// A `multiple` ack is one record for each delivery it settles, in
    /// order: the harness's records have no other way to say it.
    fn ack(ptr: *anyopaque, delivery_tag: u64, opts: Client.ChannelOpts) anyerror!void {
        const self = of(ptr);
        if (self.outdated(opts)) return;
        try self.ensureConnected();
        while (opts.multiple) {
            var first: ?u64 = null;
            var it = self.delivered.keyIterator();
            while (it.next()) |tag| {
                if (tag.* < delivery_tag and (first == null or tag.* < first.?)) first = tag.*;
            }
            const tag = first orelse break;
            try self.tell(opts.correlation, tag, .ack, .{ .ack = .{ .tag = tag, .channel = opts.channel_name } });
        }
        try self.tell(opts.correlation, delivery_tag, .ack, .{ .ack = .{ .tag = delivery_tag, .channel = opts.channel_name } });
    }

    fn reject(ptr: *anyopaque, delivery_tag: u64, requeue: bool, opts: Client.ChannelOpts) anyerror!void {
        const self = of(ptr);
        if (self.outdated(opts)) return;
        try self.ensureConnected();
        try self.tell(opts.correlation, delivery_tag, .nack, .{ .nack = .{ .tag = delivery_tag, .requeue = requeue, .channel = opts.channel_name } });
    }

    fn reset(_: *anyopaque) void {}

    fn getId(ptr: *anyopaque) []const u8 {
        return of(ptr).id;
    }

    fn client(self: *TestClient) Client {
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
                .connection = connection,
            },
            .ptr = self,
        };
    }
};

// ---------------------------------------------------------------------------
// The harness's side, for tests: here, in `amqp.zig` and `amqp/default.zig`.

const testing = std.testing;

/// A pipe as two files: `[0]` reads what `[1]` writes. Blocking on both
/// ends, as the harness's fds are.
pub fn testPipe() ![2]File {
    if (builtin.os.tag == .windows) {
        const handles = try testing.io_instance.windowsCreatePipe(.{
            .server = .{ .mode = .{ .IO = .SYNCHRONOUS_NONALERT } },
            .client = .{ .mode = .{ .IO = .SYNCHRONOUS_NONALERT } },
            .outbound = true,
        });
        // outbound: the server end writes, the client end reads.
        return .{
            .{ .handle = handles[1], .flags = .{ .nonblocking = false } },
            .{ .handle = handles[0], .flags = .{ .nonblocking = false } },
        };
    } else {
        const fds = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
        return .{
            .{ .handle = fds[0], .flags = .{ .nonblocking = false } },
            .{ .handle = fds[1], .flags = .{ .nonblocking = false } },
        };
    }
}

/// A test harness on two pipes: it reads the SUT's records and writes its
/// own. `sut_input`/`sut_output` are the SUT's ends, for `factory` (or the
/// environment, `fdsValue`).
pub const TestHarness = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    sut_input: File,
    sut_output: File,
    from_sut: File,
    to_sut: ?File,
    stream: records.RecordStream,
    header_read: bool = false,
    writer: File.Writer,
    buffer: [4096]u8,
    recorder: records.Recorder,

    /// Initialises in place and writes the harness's recording header.
    pub fn init(self: *TestHarness, io: std.Io, allocator: std.mem.Allocator) !void {
        const from_sut = try testPipe();
        const to_sut = try testPipe();
        self.* = .{
            .io = io,
            .allocator = allocator,
            .sut_input = to_sut[0],
            .sut_output = from_sut[1],
            .from_sut = from_sut[0],
            .to_sut = to_sut[1],
            .stream = undefined,
            .writer = undefined,
            .buffer = undefined,
            .recorder = undefined,
        };
        self.writer = to_sut[1].writerStreaming(io, &self.buffer);
        self.stream.init(io, self.from_sut);
        self.recorder = try records.Recorder.init(io, allocator, &self.writer.interface, records.driver_name);
        try self.writer.interface.flush();
    }

    /// Closes the harness's ends (the SUT's are the factory's).
    pub fn deinit(self: *TestHarness) void {
        self.close();
        self.from_sut.close(self.io);
        self.recorder.deinit();
    }

    /// Ends the harness's stream to the SUT.
    pub fn close(self: *TestHarness) void {
        if (self.to_sut) |f| f.close(self.io);
        self.to_sut = null;
    }

    /// The factory of a mount on the SUT's ends, whose calls wait
    /// `timeout_ns` for an answer (0: forever).
    pub fn factory(self: *TestHarness, timeout_ns: u64) !factory_mod.Factory {
        const peer = try Peer.create(self.io, self.allocator, self.sut_input, self.sut_output, timeout_ns);
        return peer.factory();
    }

    /// The SUT's ends as the environment names them: `<read>,<write>`.
    pub fn fdsValue(self: *const TestHarness, buf: []u8) ![]const u8 {
        return std.fmt.bufPrint(buf, "{d},{d}", .{ handleValue(self.sut_input), handleValue(self.sut_output) });
    }

    fn handleValue(f: File) usize {
        return if (builtin.os.tag == .windows) @intFromPtr(f.handle) else @intCast(f.handle);
    }

    /// The SUT's next record (free it with `deinit`).
    pub fn next(self: *TestHarness) !records.Received {
        if (!self.header_read) {
            try self.stream.header(self.allocator);
            self.header_read = true;
        }
        while (true) {
            const frame = try self.stream.next(self.allocator) orelse return error.EndOfStream;
            return try records.Received.parse(self.allocator, frame) orelse continue;
        }
    }

    /// The SUT's next record, which must be of `op`.
    pub fn expect(self: *TestHarness, op: records.Ops) !records.Received {
        const r = try self.next();
        errdefer r.deinit(self.allocator);
        try testing.expectEqual(op, r.entry.record.op());
        return r;
    }

    /// Writes `record`, carrying `correlation`.
    pub fn send(self: *TestHarness, correlation: []const u8, record: records.Record) !void {
        try records.write(&self.recorder, correlation, record);
        try self.writer.interface.flush();
    }

    /// Acknowledges `req`.
    pub fn ack(self: *TestHarness, req: records.Received) !void {
        try self.send(req.entry.correlation, .{ .ack = .{ .tag = spanOf(req.entry.correlation) } });
    }

    /// Fails `req` with `kind`.
    pub fn fail(self: *TestHarness, req: records.Received, kind: records.ErrorKind) !void {
        try self.send(req.entry.correlation, .{ .@"error" = .{ .span = spanOf(req.entry.correlation), .kind = kind } });
    }

    /// Returns the publish `req` as unroutable, as a broker returns it: its
    /// own properties, its publisher key in `x-publisher-key`.
    pub fn returnPublish(self: *TestHarness, req: records.Received) !void {
        const p = req.entry.record.publish;
        const headers = [_]records.Header{.{ .name = "x-publisher-key", .value = p.publisher_key }};
        try self.send(req.entry.correlation, .{ .@"return" = .{
            .span = spanOf(req.entry.correlation),
            .exchange = p.exchange,
            .routing_key = p.routing_key,
            .body = p.body,
            .properties = .{ .reply_to = p.reply_to, .correlation_id = p.correlation_id, .content_type = p.content_type, .headers = &headers },
        } });
    }

    /// Acknowledges the SUT's connecting: its `open_channel` records.
    pub fn acceptConnect(self: *TestHarness) !void {
        for (connect_channels) |channel| {
            const r = try self.expect(.open_channel);
            defer r.deinit(self.allocator);
            try testing.expectEqualStrings(channel, r.entry.record.open_channel);
            try self.ack(r);
        }
    }
};

fn publishOnce(c: Client, body: []const u8, opts: Client.ChannelOpts) anyerror!void {
    return c.publish(.{ .body = body, .options = .{
        .exchange = "amq.topic",
        .routing_key = "client.heartbeat",
        .publisher_key = "heartbeat",
        .norecord = false,
        .reply_to = "back",
        .expiration = 30,
    } }, opts);
}

fn bindOnce(c: Client, tag: []const u8) anyerror![]const u8 {
    return c.bind(null, "client.#", "amq.topic", .{ .consumer_tag = tag });
}

fn connectOnce(c: Client) anyerror!void {
    return c.connect();
}

/// A mount's factory on `h` and one client of it.
const Fixture = struct {
    f: factory_mod.Factory,
    member: factory_mod.Member,

    fn init(h: *TestHarness, timeout_ns: u64) !Fixture {
        const f = try h.factory(timeout_ns);
        errdefer f.deinit();
        return .{ .f = f, .member = try f.make("amqp-0") };
    }

    fn deinit(self: Fixture) void {
        self.member.deinit();
        self.f.deinit();
    }
};

test "connecting opens the real client's channels; a publish goes to the harness as a publish record, and its ack completes it" {
    const io = testing.io;
    var h: TestHarness = undefined;
    try h.init(io, testing.allocator);
    defer h.deinit();
    const fx = try Fixture.init(&h, 0);
    defer fx.deinit();
    const c = fx.member.client;
    try testing.expect(!fx.member.isConnected());

    var connecting = try io.concurrent(connectOnce, .{c});
    try h.acceptConnect();
    try connecting.await(io);
    try testing.expect(fx.member.isConnected());

    const cause = CorrelationID.newRoot(io, 1, 0xcafe).toBytes();
    var publishing = try io.concurrent(publishOnce, .{ c, "{\"beat\":1}", Client.ChannelOpts{ .correlation = &cause } });
    const req = try h.expect(.publish);
    defer req.deinit(testing.allocator);
    try testing.expectEqualSlices(u8, &cause, req.entry.correlation);
    const p = req.entry.record.publish;
    try testing.expectEqualStrings("{\"beat\":1}", p.body);
    try testing.expectEqualStrings("amq.topic", p.exchange);
    try testing.expectEqualStrings("client.heartbeat", p.routing_key);
    try testing.expectEqualStrings("heartbeat", p.publisher_key);
    try testing.expectEqualStrings("back", p.reply_to.?);
    try testing.expectEqual(@as(?u64, 30), p.expiration);
    try testing.expectEqualStrings(schema.content_type_json, p.content_type);
    try testing.expect(!p.replay);
    try h.ack(req);
    try publishing.await(io);
    // Nothing came back.
    try testing.expectEqual(null, try c.getReturns(0));
}

test "a deliver record reaches consume on a client that bound its consumer tag; the ack carries its correlation id" {
    const io = testing.io;
    const a = testing.allocator;
    var h: TestHarness = undefined;
    try h.init(io, a);
    defer h.deinit();
    const fx = try Fixture.init(&h, 0);
    defer fx.deinit();
    const c = fx.member.client;

    var binding = try io.concurrent(bindOnce, .{ c, "consume" });
    try h.acceptConnect();
    {
        const req = try h.expect(.bind);
        defer req.deinit(a);
        const b = req.entry.record.bind;
        try testing.expectEqual(null, b.queue);
        try testing.expectEqualStrings("client.#", b.routing_key);
        try testing.expectEqualStrings("consume", b.consumer_tag);
        try h.ack(req);
    }
    try testing.expectEqualStrings("consume", try binding.await(io));

    const origin = CorrelationID.newRoot(io, 2, 0xbeef).toBytes();
    // A message for a consumer nobody bound waits; this one is consumed.
    try h.send(&origin, .{ .deliver = .{ .consumer_tag = "elsewhere", .delivery_tag = 1, .redelivered = false, .exchange = "amq.topic", .routing_key = "x", .body = "not mine", .properties = .{} } });
    const headers = [_]records.Header{.{ .name = Client.replay_header, .value = "1" }};
    try h.send(&origin, .{ .deliver = .{
        .consumer_tag = "consume",
        .delivery_tag = 2,
        .redelivered = true,
        .exchange = "amq.topic",
        .routing_key = "client.ack.7",
        .body = "{\"id\":7}",
        .properties = .{ .reply_to = "back", .content_type = "application/json", .headers = &headers },
    } });
    var got = (try c.consume(5 * std.time.ns_per_s)).?;
    defer got.deinit();
    const m = got.incoming;
    try testing.expectEqualStrings("consume", m.consumer_tag);
    try testing.expectEqual(2, m.delivery_tag);
    try testing.expect(m.redelivered);
    try testing.expectEqualStrings("client.ack.7", m.routing_key);
    try testing.expectEqualStrings("{\"id\":7}", m.message.body);
    try testing.expectEqualStrings("back", m.message.basic_properties.reply_to.?);
    try testing.expect(m.message.basic_properties.eventProperties().replay);
    // The deliver's trace, though the message has no correlation id.
    try testing.expectEqual(null, m.message.basic_properties.correlation_id);
    try testing.expectEqual(CorrelationID.fromBytes(origin), m.trace);
    try testing.expectEqual(CorrelationID.fromBytes(origin), m.eventProperties().correlation_id);
    try testing.expectEqual(null, try c.consume(0));

    try c.ack(2, .{});
    const settled = try h.expect(.ack);
    defer settled.deinit(a);
    try testing.expectEqual(2, settled.entry.record.ack.tag);
    try testing.expectEqualSlices(u8, &origin, settled.entry.correlation);
    // A tag the harness never delivered: a new trace.
    try c.reject(99, true, .{});
    const rejected = try h.expect(.nack);
    defer rejected.deinit(a);
    try testing.expectEqual(99, rejected.entry.record.nack.tag);
    try testing.expect(rejected.entry.record.nack.requeue);
    try testing.expect(!std.mem.eql(u8, &origin, rejected.entry.correlation));
}

test "a return answering a publish completes it, and the message comes back as basic.return" {
    const io = testing.io;
    const a = testing.allocator;
    var h: TestHarness = undefined;
    try h.init(io, a);
    defer h.deinit();
    const fx = try Fixture.init(&h, 0);
    defer fx.deinit();
    const c = fx.member.client;

    var publishing = try io.concurrent(publishOnce, .{ c, "lost", Client.ChannelOpts{} });
    try h.acceptConnect();
    const req = try h.expect(.publish);
    defer req.deinit(a);
    try h.returnPublish(req);
    try publishing.await(io);

    var returned = (try c.getReturns(0)).?;
    defer returned.deinit();
    try testing.expectEqualStrings("lost", returned.message.body);
    try testing.expectEqualStrings("client.heartbeat", returned.routing_key);
    try testing.expectEqualStrings("heartbeat", returned.message.basic_properties.headers.get("x-publisher-key").?);
    try testing.expectEqual(null, try c.getReturns(0));
}

/// Whether a returned message was there. Not the message itself: Zig 0.17.1's
/// `Io.Threaded` writes a task's 16-byte-aligned result up to 8 bytes past its
/// allocation (`Future.create` sizes it as if the block were so aligned).
fn getReturnsOnce(c: Client) anyerror!bool {
    var returned = try c.getReturns(0) orelse return false;
    returned.deinit();
    return true;
}

test "a return goes to the client that published it; one that answers no waiting publish is dropped" {
    const io = testing.io;
    const a = testing.allocator;
    var h: TestHarness = undefined;
    try h.init(io, a);
    defer h.deinit();
    const f = try h.factory(200 * std.time.ns_per_ms);
    defer f.deinit();
    const ma = try f.make("amqp-0");
    defer ma.deinit();
    const mb = try f.make("amqp-1");
    defer mb.deinit();
    const ca = ma.client;
    const cb = mb.client;
    for ([_]Client{ ca, cb }) |c| {
        var connecting = try io.concurrent(connectOnce, .{c});
        try h.acceptConnect();
        try connecting.await(io);
    }

    // A's publish comes back: B, which consumes and takes returns too,
    // doesn't get it; A does, by `consume` and by `getReturns`.
    for ([_][]const u8{ "first", "second" }) |body| {
        var publishing = try io.concurrent(publishOnce, .{ ca, body, Client.ChannelOpts{} });
        const req = try h.expect(.publish);
        defer req.deinit(a);
        try h.returnPublish(req);
        try publishing.await(io);
        try testing.expectEqual(null, try cb.consume(0));
        try testing.expectEqual(null, try cb.getReturns(0));
        var got: Client.Response = if (std.mem.eql(u8, body, "first"))
            (try ca.consume(0)).?
        else
            .{ .returned = (try ca.getReturns(0)).? };
        defer got.deinit();
        try testing.expectEqualStrings(body, got.returned.message.body);
        try testing.expectEqual(traceOf(req.entry.correlation), got.returned.trace);
        try testing.expectEqual(null, try ca.getReturns(0));
    }

    // A return for a publish that timed out, and one for a call nobody
    // made: neither reaches a client.
    var silent = try io.concurrent(publishOnce, .{ ca, "late", Client.ChannelOpts{} });
    const late = try h.expect(.publish);
    defer late.deinit(a);
    try testing.expectError(error.Disconnected, silent.await(io));
    try h.returnPublish(late);
    const stranger = CorrelationID.newRoot(io, 3, 0xd00d).toBytes();
    try h.send(&stranger, .{ .@"return" = .{ .span = spanOf(&stranger), .exchange = "amq.topic", .routing_key = "x", .body = "stranger", .properties = .{} } });
    // B's publish is answered after both: they were read by the time it
    // completes.
    var acked = try io.concurrent(publishOnce, .{ cb, "acked", Client.ChannelOpts{} });
    {
        const req = try h.expect(.publish);
        defer req.deinit(a);
        try h.ack(req);
    }
    try acked.await(io);
    try testing.expectEqual(null, try cb.consume(0));
    try testing.expectEqual(null, try cb.getReturns(0));
    // A reconnects to look.
    var looking = try io.concurrent(getReturnsOnce, .{ca});
    try h.acceptConnect();
    try testing.expect(!try looking.await(io));
}

test "an error record fails the call as the real client fails; no answer in time is error.Disconnected" {
    const io = testing.io;
    const a = testing.allocator;
    var h: TestHarness = undefined;
    try h.init(io, a);
    defer h.deinit();
    const fx = try Fixture.init(&h, 100 * std.time.ns_per_ms);
    defer fx.deinit();
    const c = fx.member.client;

    var connecting = try io.concurrent(connectOnce, .{c});
    try h.acceptConnect();
    try connecting.await(io);

    // The broker closed the channel: the call fails, the connection stays.
    var refused_channel = try io.concurrent(publishOnce, .{ c, "1", Client.ChannelOpts{} });
    {
        const req = try h.expect(.publish);
        defer req.deinit(a);
        try h.fail(req, .other);
    }
    try testing.expectError(error.ChannelClosed, refused_channel.await(io));
    try testing.expect(fx.member.isConnected());

    // The connection is refused: the client is disconnected.
    var refused = try io.concurrent(publishOnce, .{ c, "2", Client.ChannelOpts{} });
    {
        const req = try h.expect(.publish);
        defer req.deinit(a);
        try h.fail(req, .refused);
    }
    try testing.expectError(error.Disconnected, refused.await(io));
    try testing.expect(!fx.member.isConnected());

    // The next call reconnects; a refused reconnect fails it.
    var reconnecting = try io.concurrent(publishOnce, .{ c, "3", Client.ChannelOpts{} });
    {
        const req = try h.expect(.open_channel);
        defer req.deinit(a);
        try h.fail(req, .refused);
    }
    try testing.expectError(error.Disconnected, reconnecting.await(io));

    // No answer within the mount's timeout; the late answer goes nowhere.
    var silent = try io.concurrent(publishOnce, .{ c, "4", Client.ChannelOpts{} });
    try h.acceptConnect();
    const late = try h.expect(.publish);
    defer late.deinit(a);
    try testing.expectError(error.Disconnected, silent.await(io));
    try testing.expect(!fx.member.isConnected());
    try h.ack(late);
}

test "the harness ending its stream fails the waiting call and every later one" {
    const io = testing.io;
    const a = testing.allocator;
    var h: TestHarness = undefined;
    try h.init(io, a);
    defer h.deinit();
    const fx = try Fixture.init(&h, 0);
    defer fx.deinit();
    const c = fx.member.client;

    var connecting = try io.concurrent(connectOnce, .{c});
    const req = try h.expect(.open_channel);
    req.deinit(a);
    h.close();
    try testing.expectError(error.TestHarnessClosed, connecting.await(io));
    try testing.expectError(error.TestHarnessClosed, c.connect());
    try testing.expectError(error.TestHarnessClosed, c.getReturns(0));
}

test "a mount's fds come from KW_TEST_CLIENT_<KEY>" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("KW_TEST_CLIENT_EVENTS", try envName(&buf, "events"));
    try testing.expectError(error.NameTooLong, envName(buf[0..16], "events"));

    const files = try parseFds("3,4");
    const want: [2]usize = .{ 3, 4 };
    for (files, want) |f, n| try testing.expectEqual(n, TestHarness.handleValue(f));
    for ([_][]const u8{ "", "3", "3;4", "x,4", "3,", "-1,4" }) |bad| {
        try testing.expectError(error.InvalidTestClientFds, parseFds(bad));
    }

    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    var conf: BaseConfig = .{ .credentials = .{ .username = "", .password = "" } };
    const mount: factory_mod.Mount = .{ .key = "events", .configuration = &conf, .environ = &environ };
    try testing.expectError(error.TestClientFdsMissing, forMount(testing.io, testing.allocator, mount));
    try environ.put("KW_TEST_CLIENT_EVENTS", "3");
    try testing.expectError(error.InvalidTestClientFds, forMount(testing.io, testing.allocator, mount));

    // The harness's fds: the mount's clients talk to it.
    var h: TestHarness = undefined;
    try h.init(testing.io, testing.allocator);
    defer h.deinit();
    var value: [64]u8 = undefined;
    try environ.put("KW_TEST_CLIENT_EVENTS", try h.fdsValue(&value));
    const f = try forMount(testing.io, testing.allocator, mount);
    defer f.deinit();
    const member = try f.make("amqp-0");
    defer member.deinit();
    var connecting = try testing.io.concurrent(connectOnce, .{member.client});
    try h.acceptConnect();
    try connecting.await(testing.io);
}
