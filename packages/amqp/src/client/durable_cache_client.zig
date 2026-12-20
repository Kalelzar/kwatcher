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

const Ops = @import("../recording/ops.zig").Ops;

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
    rec.recorder = try Recorder(Ops).init(self.io, self.allocator, &rec.writer.interface);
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
    try rec.recorder.op(.open_channel);
    try rec.recorder.str(name);
    try self.recordFlushed(rec, .open_channel);
}

/// Close an open channel.
fn closeChannel(ptr: *anyopaque, name: []const u8) anyerror!void {
    const self = getSelf(ptr);
    errdefer self.failure();
    const rec = self.recording orelse return error.InvalidState;
    try rec.recorder.op(.close_channel);
    try rec.recorder.str(name);
    try self.recordFlushed(rec, .close_channel);
}

/// Declare a new ephemeral queue.
/// Returns the name of the newly generated queue.
fn declareEphemeralQueue(ptr: *anyopaque) anyerror![]const u8 {
    const self = getSelf(ptr);
    errdefer self.failure();
    const rec = self.recording orelse return error.InvalidState;
    const anchor = try rec.recorder.anchor();
    try rec.recorder.op(.declare_ephemeral_queue);
    try rec.recorder.str(anchor);
    try self.recordFlushed(rec, .declare_ephemeral_queue);
    return anchor;
}

/// Declare a new durable queue with the given name.
/// Returns the name of the newly generated queue.
fn declareDurableQueue(ptr: *anyopaque, queue: []const u8) anyerror![]const u8 {
    const self = getSelf(ptr);
    errdefer self.failure();
    const rec = self.recording orelse return error.InvalidState;
    try rec.recorder.op(.declare_durable_queue);
    try rec.recorder.str(queue);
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
    try rec.recorder.op(.bind);
    try rec.recorder.strOpt(queue);
    try rec.recorder.str(route);
    try rec.recorder.str(exchange);
    try rec.recorder.strOpt(opts.channel_name);
    const consumer_tag = try rec.recorder.anchor();
    try rec.recorder.str(consumer_tag);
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
    try rec.recorder.op(.unbind);
    try rec.recorder.str(consumer_tag);
    try rec.recorder.strOpt(opts.channel_name);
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
    try rec.recorder.op(.publish);
    try rec.recorder.strOpt(opts.channel_name);
    try rec.recorder.str(message.body);
    try rec.recorder.str(message.options.routing_key);
    try rec.recorder.str(message.options.exchange);
    try rec.recorder.strOpt(message.options.reply_to);
    try rec.recorder.strOpt(message.options.correlation_id);
    try rec.recorder.byteOpt(u64, message.options.expiration);
    try rec.recorder.str(message.options.publisher_key);
    try rec.recorder.str(message.options.content_type);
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
        try std.testing.expectEqual(13, sample.active_recording_bytes); // Header of the current file only.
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
