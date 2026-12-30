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

const core = @import("kw-core");
const metric = @import("../driver_metrics.zig");
const schema = core.schema;
const config = core.config;
const Recorder = core.recorder.Recorder;
const CorrelationID = core.event.CorrelationID;

const ops = @import("../recording/ops.zig");
const Ops = ops.Ops;

const Client = @import("client.zig");
const ChannelOpts = Client.ChannelOpts;
const Response = Client.Response;

const DurableCacheClient = @This();

io: std.Io,
id: []const u8,
allocator: std.mem.Allocator,
recording: ?*Recording = null,
recording_sequence: u64 = 0,
config_file: config.BaseConfig,
metrics: if (metric.enabled) ?*metric.State else void = if (metric.enabled) null else {},

/// @owner client
const Recording = struct {
    buffer: [4096]u8,
    file: std.Io.File,
    writer: std.Io.File.Writer,
    recorder: Recorder(Ops),
    filepath: []const u8,
    temppath: []const u8,
    accounted_bytes: if (metric.enabled) u64 else void,
};

pub const Registry = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    mutex: std.Io.Mutex = .init,
    clients: std.StringHashMapUnmanaged(*DurableCacheClient) = .{},
    metrics: if (metric.enabled) ?*metric.State else void = if (metric.enabled) null else {},

    pub fn init(io: std.Io, allocator: std.mem.Allocator) Registry {
        return .{ .io = io, .allocator = allocator };
    }

    pub fn deinit(self: *Registry) void {
        var it = self.clients.valueIterator();
        while (it.next()) |c| {
            c.*.deinit();
            self.allocator.destroy(c.*);
        }
        self.clients.deinit(self.allocator);
    }

    ///FIXME: rename to getOrCreate
    pub fn get(self: *Registry, primary_id: []const u8, config_file: config.BaseConfig) !Client {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const gop = try self.clients.getOrPut(self.allocator, primary_id);
        if (!gop.found_existing) {
            errdefer _ = self.clients.remove(primary_id);
            const dcc = try self.allocator.create(DurableCacheClient);
            errdefer self.allocator.destroy(dcc);
            dcc.* = try DurableCacheClient.init(self.io, self.allocator, config_file);
            if (metric.enabled) dcc.metrics = self.metrics;
            gop.value_ptr.* = dcc;
        }

        return gop.value_ptr.*.client();
    }
};

pub fn init(io: std.Io, allocator: std.mem.Allocator, config_file: config.BaseConfig) !DurableCacheClient {
    var nonce: u128 = undefined;
    io.random(std.mem.asBytes(&nonce));
    return .{
        .io = io,
        .allocator = allocator,
        .id = try allocator.print("dcc_{x}", .{nonce}),
        .config_file = config_file,
    };
}

pub fn deinit(self: *DurableCacheClient) void {
    self.finalize();
    self.allocator.free(self.id);
}

/// Creates a new file for recordings
fn nextFile(self: *DurableCacheClient) ![]const u8 {
    const file_name =
        try self.allocator.print(
            "{s}/{}_{s}_{x:0>16}.rcd",
            .{ self.config_file.config.recording_dir, std.Io.Clock.real.now(self.io).toSeconds(), self.id, self.recording_sequence },
        );
    return file_name;
}

/// Flush, close, and rename the current recording, if any.
fn finalize(self: *DurableCacheClient) void {
    const rec = self.recording orelse return;
    self.recording = null;
    self.accountBytes(rec, 0);
    rec.writer.interface.flush() catch |e| {
        self.failure();
        std.log.err("Failed to flush recording '{s}' with '{}'", .{ rec.temppath, e });
    };
    rec.file.close(self.io);
    std.Io.Dir.cwd().rename(rec.temppath, .cwd(), rec.filepath, self.io) catch |e| {
        self.failure();
        std.log.err("Failed to rename part file '{s}' to '{s}' with '{}'", .{ rec.temppath, rec.filepath, e });
    };
    self.allocator.free(rec.filepath);
    self.allocator.free(rec.temppath);
    rec.recorder.deinit();
    self.allocator.destroy(rec);
}

fn getSelf(ptr: *anyopaque) *DurableCacheClient {
    return @ptrCast(@alignCast(ptr));
}

/// Returns the intrinsic id of the client.
/// NOTE: You are probably looking for @see{ClientRegistry.id} instead.
fn getId(ptr: *anyopaque) []const u8 {
    const self = getSelf(ptr);
    return self.id;
}

fn failure(self: *DurableCacheClient) void {
    if (metric.enabled) metric.State.count(self.metrics, .recording_failures);
}

fn accountBytes(self: *DurableCacheClient, rec: *Recording, bytes: u64) void {
    if (metric.enabled) if (self.metrics) |m| {
        m.replaceRecordingBytes(rec.accounted_bytes, bytes);
        rec.accounted_bytes = bytes;
    };
}

/// A new root id's bytes, as wide as core's `CorrelationID` encodes them.
const RootIdBytes = @typeInfo(@TypeOf(CorrelationID.toBytes)).@"fn".return_type.?;

/// The correlation id a record carries: the caller's (the event that caused
/// the call), or, for a call made outside any event (topology the driver
/// sets up itself), the id of a new trace rooted at the op.
fn recordCause(self: *DurableCacheClient, given: []const u8, comptime op: Ops, buf: *RootIdBytes) []const u8 {
    if (given.len > 0) return given;
    const op_id = comptime CorrelationID.hash("amqp:durable_cache:" ++ @tagName(op));
    buf.* = CorrelationID.newRoot(self.io, 0, op_id).toBytes();
    return buf;
}

/// Flush the operation before counting it or rotating the recording.
fn recordFlushed(self: *DurableCacheClient, rec: *Recording, op: Ops) !void {
    try rec.writer.interface.flush();
    const written = rec.writer.logicalPos();
    self.accountBytes(rec, written);
    if (metric.enabled) metric.State.recordOperation(self.metrics, op);
    if (written >= self.config_file.config.recording_max_bytes) {
        self.finalize();
        try self.startRecording();
    }
}

/// Start a new recording.
/// A no-op when already recording.
pub fn connect(ptr: *anyopaque) anyerror!void {
    const self = getSelf(ptr);
    if (self.recording != null) {
        return;
    }

    errdefer self.failure();
    try self.startRecording();
}

/// Start a new recording
fn startRecording(self: *DurableCacheClient) !void {
    const filepath = try self.nextFile();
    errdefer self.allocator.free(filepath);
    const temppath = try std.mem.concat(self.allocator, u8, &.{ filepath, ".part" });
    errdefer self.allocator.free(temppath);

    if (std.fs.path.dirname(filepath)) |d| {
        try std.Io.Dir.cwd().createDirPath(self.io, d);
    }

    const rec = try self.allocator.create(Recording);
    errdefer self.allocator.destroy(rec);
    rec.filepath = filepath;
    rec.temppath = temppath;
    rec.file = try std.Io.Dir.cwd().createFile(self.io, temppath, .{ .exclusive = true });
    errdefer rec.file.close(self.io);
    rec.writer = rec.file.writerStreaming(self.io, &rec.buffer);
    rec.recorder = try Recorder(Ops).init(self.io, self.allocator, &rec.writer.interface, ops.driver_name);
    errdefer rec.recorder.deinit();
    try rec.writer.interface.flush();
    self.recording = rec;
    self.recording_sequence += 1;
    if (metric.enabled) {
        rec.accounted_bytes = 0;
        self.accountBytes(rec, rec.writer.logicalPos());
        metric.State.count(self.metrics, .recordings_created);
    }
}

/// Finalize the current recording.
/// A no-op when not recording.
fn disconnect(ptr: *anyopaque) anyerror!void {
    const self = getSelf(ptr);
    self.finalize();
}

/// Open a new channel with the given name.
fn openChannel(ptr: *anyopaque, name: []const u8) anyerror!void {
    const self = getSelf(ptr);
    errdefer self.failure();
    const rec = self.recording orelse return error.InvalidState;
    var id: RootIdBytes = undefined;
    try rec.recorder.begin(.open_channel, self.recordCause("", .open_channel, &id));
    try rec.recorder.str(name);
    try rec.recorder.end();
    try self.recordFlushed(rec, .open_channel);
}

/// Close an open channel.
fn closeChannel(ptr: *anyopaque, name: []const u8) anyerror!void {
    const self = getSelf(ptr);
    errdefer self.failure();
    const rec = self.recording orelse return error.InvalidState;
    var id: RootIdBytes = undefined;
    try rec.recorder.begin(.close_channel, self.recordCause("", .close_channel, &id));
    try rec.recorder.str(name);
    try rec.recorder.end();
    try self.recordFlushed(rec, .close_channel);
}

/// Declare a new ephemeral queue.
/// Returns the name of the newly generated queue.
fn declareEphemeralQueue(ptr: *anyopaque) anyerror![]const u8 {
    const self = getSelf(ptr);
    errdefer self.failure();
    const rec = self.recording orelse return error.InvalidState;
    const anchor = try rec.recorder.anchor();
    errdefer self.allocator.free(anchor);
    var id: RootIdBytes = undefined;
    try rec.recorder.begin(.declare_ephemeral_queue, self.recordCause("", .declare_ephemeral_queue, &id));
    try rec.recorder.str(anchor);
    try rec.recorder.end();
    try self.recordFlushed(rec, .declare_ephemeral_queue);
    return anchor;
}

/// Declare a new durable queue with the given name.
/// Returns the name of the newly generated queue.
fn declareDurableQueue(ptr: *anyopaque, queue: []const u8) anyerror![]const u8 {
    const self = getSelf(ptr);
    errdefer self.failure();
    const rec = self.recording orelse return error.InvalidState;
    var id: RootIdBytes = undefined;
    try rec.recorder.begin(.declare_durable_queue, self.recordCause("", .declare_durable_queue, &id));
    try rec.recorder.str(queue);
    try rec.recorder.end();
    try self.recordFlushed(rec, .declare_durable_queue);
    return queue;
}

/// Binds a consumer with a routing key to a given queue over an exchange.
/// Returns the consumer tag of the new binding.
/// NOTE: The queue will be created if it doesn't exist (as a durable queue)
/// Passing null to queue will create a new ephemeral queue instead.
fn bind(
    ptr: *anyopaque,
    queue: ?[]const u8,
    route: []const u8,
    exchange: []const u8,
    opts: Client.BindOpts,
) anyerror![]const u8 {
    const self = getSelf(ptr);
    errdefer self.failure();
    const rec = self.recording orelse return error.InvalidState;
    const consumer_tag = try rec.recorder.anchor();
    errdefer self.allocator.free(consumer_tag);
    // Not for a replay: a record can't say `own`, so the replaying client
    // would take everybody's dead letters. The driver binds again itself.
    if (opts.own) return consumer_tag;
    var id: RootIdBytes = undefined;
    try rec.recorder.begin(.bind, self.recordCause(opts.correlation, .bind, &id));
    try rec.recorder.strOpt(queue);
    try rec.recorder.str(route);
    try rec.recorder.str(exchange);
    try rec.recorder.strOpt(opts.channel_name);
    try rec.recorder.str(consumer_tag);
    try rec.recorder.end();
    try self.recordFlushed(rec, .bind);
    return consumer_tag;
}

/// Unbinds a consumer from the broker.
fn unbind(
    ptr: *anyopaque,
    consumer_tag: []const u8,
    opts: ChannelOpts,
) anyerror!void {
    const self = getSelf(ptr);
    errdefer self.failure();
    const rec = self.recording orelse return error.InvalidState;
    var id: RootIdBytes = undefined;
    try rec.recorder.begin(.unbind, self.recordCause(opts.correlation, .unbind, &id));
    try rec.recorder.str(consumer_tag);
    try rec.recorder.strOpt(opts.channel_name);
    try rec.recorder.end();
    try self.recordFlushed(rec, .unbind);
}

/// This is a NOOP. You can't consume a message while recording.
/// Given timeouts will be respected.
fn consume(ptr: *anyopaque, timeout_ns: i64) anyerror!?Response {
    const self = getSelf(ptr);
    if (timeout_ns > 0) self.io.sleep(.fromNanoseconds(@intCast(timeout_ns)), .awake) catch {};
    return null;
}

/// This is a NOOP. You can't return a message while recording
/// Given timeouts will be respected.
fn getReturns(ptr: *anyopaque, timeout_ns: i64) anyerror!?Client.ReturnedMessage {
    const self = getSelf(ptr);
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
    errdefer self.failure();
    const rec = self.recording orelse return error.InvalidState;
    if (message.options.norecord) return;
    var id: RootIdBytes = undefined;
    try rec.recorder.begin(.publish, self.recordCause(opts.correlation, .publish, &id));
    try rec.recorder.strOpt(opts.channel_name);
    try rec.recorder.str(message.body);
    try rec.recorder.str(message.options.routing_key);
    try rec.recorder.str(message.options.exchange);
    try rec.recorder.strOpt(message.options.reply_to);
    // The message's own property: an application may set a value that is
    // not a kwatcher correlation id. The record's id is the cause above.
    try rec.recorder.strOpt(message.options.correlation_id);
    try rec.recorder.intOpt(u64, message.options.expiration);
    try rec.recorder.str(message.options.publisher_key);
    try rec.recorder.str(message.options.content_type);
    try rec.recorder.end();
    try self.recordFlushed(rec, .publish);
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

/// Flushes the recording buffer so records written so far are durable.
fn reset(ptr: *anyopaque) void {
    const self = getSelf(ptr);
    if (self.recording) |rec| {
        rec.writer.interface.flush() catch |e| {
            self.failure();
            std.log.err("Failed to flush recording '{s}' with '{}'", .{ rec.temppath, e });
            return;
        };
        self.accountBytes(rec, rec.writer.logicalPos());
    }
}

pub fn client(self: *DurableCacheClient) Client {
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

test "the durable client accounts for flushed operations and active bytes" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    var mount: metric.State = .{};
    var storage = try DurableCacheClient.init(io, a, .{
        .credentials = .{ .username = "", .password = "" },
        .config = .{ .recording_dir = path },
    });
    defer storage.deinit();
    if (metric.enabled) storage.metrics = &mount;
    const c = storage.client();
    try c.connect();
    try c.openChannel("test");
    try c.publish(.{ .body = "{}", .options = .{
        .routing_key = "test",
        .exchange = "test",
        .publisher_key = "test",
        .norecord = true,
    } }, .{});
    if (metric.enabled) {
        const sample = mount.snapshot().?;
        try std.testing.expectEqual(1, sample.get(.recordings_created));
        try std.testing.expectEqual(1, sample.recorded_operations[@backingInt(Ops.open_channel)]);
        try std.testing.expectEqual(0, sample.recorded_operations[@backingInt(Ops.publish)]);
        try std.testing.expect(sample.active_recording_bytes > 0);
    }
    try c.disconnect();
    if (metric.enabled) try std.testing.expectEqual(0, mount.snapshot().?.active_recording_bytes);
}

test "a binding to the client's own dead letters is not recorded: a replay would take everyone's" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    var storage = try DurableCacheClient.init(io, a, .{
        .credentials = .{ .username = "", .password = "" },
        .config = .{ .recording_dir = path },
    });
    defer storage.deinit();
    const c = storage.client();
    try c.connect();
    a.free(try c.bind(null, "beat", Client.grave, .{ .own = true }));
    a.free(try c.bind(null, "beat", "amq.direct", .{}));
    try c.disconnect();

    var r = try readOnlyRecording(tmp.dir, path);
    defer r.deinit();
    _ = try r.header();
    try std.testing.expectEqual(Ops.bind, (try r.next()).?.op);
    _ = try r.strOpt(); // queue
    _ = try r.str(); // routing key
    try std.testing.expectEqualStrings("amq.direct", try r.str());
    _ = try r.strOpt(); // channel
    _ = try r.str(); // consumer tag
    try std.testing.expectEqual(null, try r.next());
}

test "rotation preserves both flushed publishes for replay" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    var mount: metric.State = .{};
    var storage = try DurableCacheClient.init(io, a, .{
        .credentials = .{ .username = "", .password = "" },
        .config = .{ .recording_dir = path, .recording_max_bytes = 16 },
    });
    defer storage.deinit();
    if (metric.enabled) storage.metrics = &mount;
    const c = storage.client();
    const options: schema.MessageOptions = .{ .exchange = "test", .routing_key = "route", .publisher_key = "test", .norecord = false };
    try c.connect();
    try c.publish(.{ .body = "first", .options = options }, .{});
    try c.publish(.{ .body = "second", .options = options }, .{});
    if (metric.enabled) {
        const sample = mount.snapshot().?;
        try std.testing.expectEqual(3, sample.get(.recordings_created));
        try std.testing.expectEqual(2, sample.recorded_operations[@backingInt(Ops.publish)]);
        try std.testing.expectEqual(19, sample.active_recording_bytes); // Header of the current file only.
    }
    try c.disconnect();

    var out: [4096]u8 = undefined;
    var writer = std.Io.Writer.fixed(&out);
    var broker = Client.Logging.init(io, &writer);
    var manager = try @import("../recording/replay.zig").ReplayManager.init(io, a, path, broker.client());
    defer manager.deinit();
    if (metric.enabled) manager.metrics = &mount;
    try manager.replay();
    const first = std.mem.find(u8, writer.buffered(), "first") orelse return error.FirstPublishLost;
    const second = std.mem.find(u8, writer.buffered(), "second") orelse return error.SecondPublishLost;
    try std.testing.expect(first < second);
    if (metric.enabled) {
        const sample = mount.snapshot().?;
        try std.testing.expectEqual(3, sample.get(.recordings_replayed));
        try std.testing.expectEqual(2, sample.replayed_operations[@backingInt(Ops.publish)]);
        try std.testing.expectEqual(0, sample.active_recording_bytes);
    }
}

/// Reads the one finished recording in `dir`.
fn readOnlyRecording(dir: std.Io.Dir, path: []const u8) !core.reader.Reader(Ops) {
    const io = std.testing.io;
    var it = dir.iterate();
    var found: ?core.reader.Reader(Ops) = null;
    errdefer if (found) |*f| f.deinit();
    while (try it.next(io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".rcd")) continue;
        if (found != null) return error.MoreThanOneRecording;
        const full = try std.fs.path.join(std.testing.allocator, &.{ path, entry.name });
        defer std.testing.allocator.free(full);
        found = try core.reader.Reader(Ops).init(io, std.testing.allocator, full);
    }
    return found orelse error.NoRecording;
}

test "the durable client writes KWRC v4 with each record's causing correlation id" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    var storage = try DurableCacheClient.init(io, a, .{
        .credentials = .{ .username = "", .password = "" },
        .config = .{ .recording_dir = path },
    });
    defer storage.deinit();
    const c = storage.client();
    const cause = CorrelationID.newRoot(io, 7, 9).toBytes();

    try c.connect();
    try c.openChannel("chan");
    const tag = try c.bind("queue", "route", "exchange", .{ .channel_name = "chan", .correlation = &cause });
    defer a.free(tag);
    const options: schema.MessageOptions = .{
        .exchange = "exchange",
        .routing_key = "route",
        .publisher_key = "key",
        .norecord = false,
        .correlation_id = "an application's own id",
        .expiration = 60,
    };
    try c.publish(.{ .body = "first", .options = options }, .{ .channel_name = "chan", .correlation = &cause });
    var bare = options;
    bare.correlation_id = null;
    bare.expiration = null;
    try c.publish(.{ .body = "second", .options = bare }, .{ .correlation = &cause });
    try c.unbind(tag, .{ .correlation = &cause });
    try c.disconnect();

    var r = try readOnlyRecording(tmp.dir, path);
    defer r.deinit();
    const h = try r.header();
    try std.testing.expectEqual(4, h.version);
    try std.testing.expectEqualStrings(ops.driver_name, h.driver);

    // Called outside any event: a new root trace stands in for the cause.
    const open = (try r.next()).?;
    try std.testing.expectEqual(Ops.open_channel, open.op);
    try std.testing.expectEqual(@sizeOf(RootIdBytes), open.correlation.len);
    const root = CorrelationID.fromBytes(open.correlation[0..@sizeOf(RootIdBytes)].*);
    try std.testing.expect(!root.isUnset());
    try std.testing.expectEqual(0, root.parent_span_id);
    try std.testing.expectEqual(CorrelationID.hash("amqp:durable_cache:open_channel"), root.root_op_id);
    try std.testing.expectEqualStrings("chan", try r.str());

    const bind_record = (try r.next()).?;
    try std.testing.expectEqual(Ops.bind, bind_record.op);
    try std.testing.expectEqualSlices(u8, &cause, bind_record.correlation);
    try std.testing.expectEqualStrings("queue", (try r.strOpt()).?);
    try std.testing.expectEqualStrings("route", try r.str());
    try std.testing.expectEqualStrings("exchange", try r.str());
    try std.testing.expectEqualStrings("chan", (try r.strOpt()).?);
    try std.testing.expectEqualStrings(tag, try r.str());

    // The record's id is the cause; the message's own property is a field.
    for ([_][]const u8{ "first", "second" }) |body| {
        const publish_record = (try r.next()).?;
        try std.testing.expectEqual(Ops.publish, publish_record.op);
        try std.testing.expectEqualSlices(u8, &cause, publish_record.correlation);
        const full = std.mem.eql(u8, body, "first");
        const channel = try r.strOpt();
        if (full) try std.testing.expectEqualStrings("chan", channel.?) else try std.testing.expectEqual(null, channel);
        try std.testing.expectEqualStrings(body, try r.str());
        try std.testing.expectEqualStrings("route", try r.str());
        try std.testing.expectEqualStrings("exchange", try r.str());
        try std.testing.expectEqual(null, try r.strOpt()); // reply_to
        const property = try r.strOpt();
        if (full) try std.testing.expectEqualStrings("an application's own id", property.?) else try std.testing.expectEqual(null, property);
        try std.testing.expectEqual(if (full) @as(?u64, 60) else null, try r.intOpt(u64));
        try std.testing.expectEqualStrings("key", try r.str());
        try std.testing.expectEqualStrings(schema.content_type_json, try r.str());
    }

    const unbind_record = (try r.next()).?;
    try std.testing.expectEqual(Ops.unbind, unbind_record.op);
    try std.testing.expectEqualSlices(u8, &cause, unbind_record.correlation);
    try std.testing.expectEqualStrings(tag, try r.str());
    try std.testing.expectEqual(null, try r.strOpt());
    try std.testing.expect((try r.next()) == null);
}

test "the durable client records a caller's cause of any width: 48 bytes" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    var storage = try DurableCacheClient.init(io, a, .{
        .credentials = .{ .username = "", .password = "" },
        .config = .{ .recording_dir = path },
    });
    defer storage.deinit();
    const c = storage.client();
    var cause: [48]u8 = undefined;
    for (&cause, 0..) |*b, i| b.* = @intCast(i + 1);

    try c.connect();
    const tag = try c.bind(null, "route", "exchange", .{ .correlation = &cause });
    defer a.free(tag);
    try c.publish(.{ .body = "wide", .options = .{
        .exchange = "exchange",
        .routing_key = "route",
        .publisher_key = "key",
        .norecord = false,
    } }, .{ .correlation = &cause });
    try c.unbind(tag, .{ .correlation = &cause });
    try c.disconnect();

    var r = try readOnlyRecording(tmp.dir, path);
    defer r.deinit();
    _ = try r.header();
    for ([_]Ops{ .bind, .publish, .unbind }) |op| {
        const record = (try r.next()).?;
        try std.testing.expectEqual(op, record.op);
        try std.testing.expectEqualSlices(u8, &cause, record.correlation);
    }
    try std.testing.expect((try r.next()) == null);
}
