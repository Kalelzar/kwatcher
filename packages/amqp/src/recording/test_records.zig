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

//! The KWRC v4 records of AMQP's KWSPEC test client
//! (`client/test_client.zig`), both directions (KWSPEC design §9.3; the
//! layouts are in kw-core's `src/utils/KWRC.md`). `write` encodes one
//! through core's `Recorder`, `next` decodes one through core's `Reader`,
//! and `RecordStream` reads whole records off an fd as they arrive.
//!
//! The ops the durable cache writes too (`open_channel` to `publish`) have
//! the durable cache's layout; the test client's `publish` adds one field
//! at its end, `replay`.

const std = @import("std");
const core = @import("kw-core");
const ops = @import("ops.zig");

pub const Ops = ops.Ops;
pub const driver_name = ops.driver_name;
pub const Recorder = core.recorder.Recorder(Ops);
pub const Reader = core.reader.Reader(Ops);

/// One AMQP header; the test client's messages carry string values only.
pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

/// The properties of a delivered or returned message.
pub const Properties = struct {
    reply_to: ?[]const u8 = null,
    /// The message's own `correlation_id` property.
    correlation_id: ?[]const u8 = null,
    content_type: ?[]const u8 = null,
    headers: []const Header = &.{},
};

pub const Bind = struct {
    /// null: an ephemeral queue.
    queue: ?[]const u8,
    routing_key: []const u8,
    exchange: []const u8,
    channel: ?[]const u8,
    consumer_tag: []const u8,
};

pub const Unbind = struct {
    consumer_tag: []const u8,
    channel: ?[]const u8,
};

pub const Publish = struct {
    channel: ?[]const u8,
    body: []const u8,
    routing_key: []const u8,
    exchange: []const u8,
    reply_to: ?[]const u8,
    /// The message's own `correlation_id` property, not the record's id.
    correlation_id: ?[]const u8,
    expiration: ?u64,
    publisher_key: []const u8,
    content_type: []const u8,
    /// A replayed publish (`x-kw-replay`). Not in the durable cache's records.
    replay: bool,
};

/// From the SUT: it acknowledges the delivery `tag`. From the harness: it
/// acknowledges the SUT's record whose span is `tag`.
pub const Ack = struct {
    tag: u64,
    channel: ?[]const u8 = null,
};

/// From the SUT: it rejects the delivery `tag`.
pub const Nack = struct {
    tag: u64,
    requeue: bool,
    channel: ?[]const u8 = null,
};

/// From the harness: a message for the SUT's consumer `consumer_tag`.
pub const Deliver = struct {
    consumer_tag: []const u8,
    delivery_tag: u64,
    redelivered: bool,
    exchange: []const u8,
    routing_key: []const u8,
    body: []const u8,
    properties: Properties,
};

/// From the harness: the publish whose span is `span` came back unroutable
/// (`basic.return`); the publish itself went out.
pub const Return = struct {
    span: u64,
    exchange: []const u8,
    routing_key: []const u8,
    body: []const u8,
    properties: Properties,
};

/// Why the harness failed a call.
pub const ErrorKind = enum(u8) {
    /// The broker refused or dropped the connection.
    refused = 0,
    /// The broker did not answer in time.
    timeout = 1,
    /// The broker refused the call itself (it closed the channel).
    other = 2,
};

/// From the harness: the SUT's record whose span is `span` failed.
pub const Failure = struct {
    span: u64,
    kind: ErrorKind,
};

/// A record of either direction; each tag is its op's name.
pub const Record = union(enum) {
    /// The channel's name.
    open_channel: []const u8,
    close_channel: []const u8,
    /// The name the client gave the queue.
    declare_ephemeral_queue: []const u8,
    declare_durable_queue: []const u8,
    bind: Bind,
    unbind: Unbind,
    publish: Publish,
    ack: Ack,
    nack: Nack,
    deliver: Deliver,
    @"return": Return,
    @"error": Failure,

    pub fn op(self: Record) Ops {
        return switch (self) {
            inline else => |_, tag| @field(Ops, @tagName(tag)),
        };
    }
};

/// A record as read: the record and the correlation id it carries.
pub const Entry = struct {
    /// Opaque bytes, borrowed from the reader's buffer.
    correlation: []const u8,
    record: Record,

    /// Frees the header lists `next` allocated.
    pub fn deinit(self: Entry, allocator: std.mem.Allocator) void {
        switch (self.record) {
            .deliver => |d| allocator.free(d.properties.headers),
            .@"return" => |r| allocator.free(r.properties.headers),
            else => {},
        }
    }
};

/// Writes one record caused by the event whose correlation id is
/// `correlation`. Nothing reaches the recorder's writer unless the whole
/// record is encoded (`Recorder.end`).
pub fn write(rec: *Recorder, correlation: []const u8, record: Record) !void {
    try rec.begin(record.op(), correlation);
    switch (record) {
        .open_channel, .close_channel, .declare_ephemeral_queue, .declare_durable_queue => |name| try rec.str(name),
        .bind => |b| {
            try rec.strOpt(b.queue);
            try rec.str(b.routing_key);
            try rec.str(b.exchange);
            try rec.strOpt(b.channel);
            try rec.str(b.consumer_tag);
        },
        .unbind => |u| {
            try rec.str(u.consumer_tag);
            try rec.strOpt(u.channel);
        },
        .publish => |p| {
            try rec.strOpt(p.channel);
            try rec.str(p.body);
            try rec.str(p.routing_key);
            try rec.str(p.exchange);
            try rec.strOpt(p.reply_to);
            try rec.strOpt(p.correlation_id);
            try rec.intOpt(u64, p.expiration);
            try rec.str(p.publisher_key);
            try rec.str(p.content_type);
            try rec.int(u8, @intFromBool(p.replay));
        },
        .ack => |a| {
            try rec.int(u64, a.tag);
            try rec.strOpt(a.channel);
        },
        .nack => |n| {
            try rec.int(u64, n.tag);
            try rec.int(u8, @intFromBool(n.requeue));
            try rec.strOpt(n.channel);
        },
        .deliver => |d| {
            try rec.str(d.consumer_tag);
            try rec.int(u64, d.delivery_tag);
            try rec.int(u8, @intFromBool(d.redelivered));
            try rec.str(d.exchange);
            try rec.str(d.routing_key);
            try rec.str(d.body);
            try writeProperties(rec, d.properties);
        },
        .@"return" => |r| {
            try rec.int(u64, r.span);
            try rec.str(r.exchange);
            try rec.str(r.routing_key);
            try rec.str(r.body);
            try writeProperties(rec, r.properties);
        },
        .@"error" => |f| {
            try rec.int(u64, f.span);
            try rec.int(u8, @backingInt(f.kind));
        },
    }
    try rec.end();
}

/// reply-to `str?`, correlation-id `str?`, content type `str?`, then the
/// headers: a `u32` count, then each header's name `str` and value `str`.
fn writeProperties(rec: *Recorder, p: Properties) !void {
    try rec.strOpt(p.reply_to);
    try rec.strOpt(p.correlation_id);
    try rec.strOpt(p.content_type);
    if (p.headers.len > std.math.maxInt(u32)) return error.FieldTooLong;
    try rec.int(u32, @intCast(p.headers.len));
    for (p.headers) |h| {
        try rec.str(h.name);
        try rec.str(h.value);
    }
}

/// Reads the recording's header: a v4 recording of amqp.
pub fn readHeader(r: *Reader) !core.recorder.RecordingHeader {
    const h = try r.header();
    if (h.version != 4 or !std.mem.eql(u8, h.driver, driver_name)) return error.InvalidRecording;
    return h;
}

/// The next record, or null at the end of the recording. Strings borrow
/// from the reader's buffer; header lists are allocated in `allocator`
/// (`Entry.deinit`). Records of ops this reader doesn't know are skipped
/// (core's reader).
pub fn next(r: *Reader, allocator: std.mem.Allocator) !?Entry {
    const rec = try r.next() orelse return null;
    // Fields are read in their recorded order, one statement each.
    const record: Record = switch (rec.op) {
        .unknown => return error.InvalidRecording,
        .open_channel => .{ .open_channel = try r.str() },
        .close_channel => .{ .close_channel = try r.str() },
        .declare_ephemeral_queue => .{ .declare_ephemeral_queue = try r.str() },
        .declare_durable_queue => .{ .declare_durable_queue = try r.str() },
        .bind => blk: {
            const queue = try r.strOpt();
            const routing_key = try r.str();
            const exchange = try r.str();
            const channel = try r.strOpt();
            const consumer_tag = try r.str();
            break :blk .{ .bind = .{ .queue = queue, .routing_key = routing_key, .exchange = exchange, .channel = channel, .consumer_tag = consumer_tag } };
        },
        .unbind => blk: {
            const consumer_tag = try r.str();
            const channel = try r.strOpt();
            break :blk .{ .unbind = .{ .consumer_tag = consumer_tag, .channel = channel } };
        },
        .publish => blk: {
            const channel = try r.strOpt();
            const body = try r.str();
            const routing_key = try r.str();
            const exchange = try r.str();
            const reply_to = try r.strOpt();
            const correlation_id = try r.strOpt();
            const expiration = try r.intOpt(u64);
            const publisher_key = try r.str();
            const content_type = try r.str();
            const replay = try readBool(r);
            break :blk .{ .publish = .{
                .channel = channel,
                .body = body,
                .routing_key = routing_key,
                .exchange = exchange,
                .reply_to = reply_to,
                .correlation_id = correlation_id,
                .expiration = expiration,
                .publisher_key = publisher_key,
                .content_type = content_type,
                .replay = replay,
            } };
        },
        .ack => blk: {
            const tag = try r.int(u64);
            const channel = try r.strOpt();
            break :blk .{ .ack = .{ .tag = tag, .channel = channel } };
        },
        .nack => blk: {
            const tag = try r.int(u64);
            const requeue = try readBool(r);
            const channel = try r.strOpt();
            break :blk .{ .nack = .{ .tag = tag, .requeue = requeue, .channel = channel } };
        },
        .deliver => blk: {
            const consumer_tag = try r.str();
            const delivery_tag = try r.int(u64);
            const redelivered = try readBool(r);
            const exchange = try r.str();
            const routing_key = try r.str();
            const body = try r.str();
            const properties = try readProperties(r, allocator);
            break :blk .{ .deliver = .{
                .consumer_tag = consumer_tag,
                .delivery_tag = delivery_tag,
                .redelivered = redelivered,
                .exchange = exchange,
                .routing_key = routing_key,
                .body = body,
                .properties = properties,
            } };
        },
        .@"return" => blk: {
            const span = try r.int(u64);
            const exchange = try r.str();
            const routing_key = try r.str();
            const body = try r.str();
            const properties = try readProperties(r, allocator);
            break :blk .{ .@"return" = .{ .span = span, .exchange = exchange, .routing_key = routing_key, .body = body, .properties = properties } };
        },
        .@"error" => blk: {
            const span = try r.int(u64);
            const kind = std.enums.fromInt(ErrorKind, try r.int(u8)) orelse return error.InvalidRecording;
            break :blk .{ .@"error" = .{ .span = span, .kind = kind } };
        },
    };
    return .{ .correlation = rec.correlation, .record = record };
}

fn readBool(r: *Reader) !bool {
    return switch (try r.int(u8)) {
        0 => false,
        1 => true,
        else => error.InvalidRecording,
    };
}

fn readProperties(r: *Reader, allocator: std.mem.Allocator) !Properties {
    const reply_to = try r.strOpt();
    const correlation_id = try r.strOpt();
    const content_type = try r.strOpt();
    const count = try r.int(u32);
    // Each header takes at least 8 bytes (two empty strings): a count the
    // record can't hold is corrupt, not an allocation to try.
    const end = r.record_end orelse return error.InvalidRecording;
    if (count > (end -| r.point) / 8) return error.InvalidRecording;
    const headers = try allocator.alloc(Header, count);
    errdefer allocator.free(headers);
    for (headers) |*h| {
        const name = try r.str();
        h.* = .{ .name = name, .value = try r.str() };
    }
    return .{ .reply_to = reply_to, .correlation_id = correlation_id, .content_type = content_type, .headers = headers };
}

/// A KWRC v4 recording of amqp read off an fd as it arrives, one whole
/// record at a time.
pub const RecordStream = struct {
    file_reader: std.Io.File.Reader,
    buffer: [4096]u8,

    /// Initialises in place: the reader points into `self`.
    pub fn init(self: *RecordStream, io: std.Io, file: std.Io.File) void {
        self.file_reader = file.readerStreaming(io, &self.buffer);
    }

    /// Reads the recording's header: a v4 recording of amqp. A stream that
    /// ends in it is `error.TestHarnessClosed`.
    pub fn header(self: *RecordStream, allocator: std.mem.Allocator) !void {
        // "KWRC", the version, the timestamp, the driver name's length.
        var head: [15 + driver_name.len]u8 = undefined;
        try self.read(head[0..15]);
        if (std.mem.readInt(u16, head[13..15], .little) != driver_name.len) return error.InvalidRecording;
        try self.read(head[15..]);
        var reader: Reader = .{ .buffer = &head, .allocator = allocator };
        _ = try readHeader(&reader);
    }

    /// The next record, whole (its length, fields and CRC), allocated in
    /// `allocator`; null when the stream ends between records. A stream
    /// that ends inside one is `error.TruncatedRecording`.
    pub fn next(self: *RecordStream, allocator: std.mem.Allocator) !?[]u8 {
        const r = &self.file_reader.interface;
        const len = r.takeInt(u32, .little) catch |e| switch (e) {
            error.EndOfStream => return if (r.bufferedLen() == 0) null else error.TruncatedRecording,
            error.ReadFailed => return self.failure(),
        };
        const frame = try allocator.alloc(u8, 4 + @as(usize, len) + 4);
        errdefer allocator.free(frame);
        std.mem.writeInt(u32, frame[0..4], len, .little);
        r.readSliceAll(frame[4..]) catch |e| switch (e) {
            error.EndOfStream => return error.TruncatedRecording,
            error.ReadFailed => return self.failure(),
        };
        return frame;
    }

    fn read(self: *RecordStream, buf: []u8) !void {
        self.file_reader.interface.readSliceAll(buf) catch |e| switch (e) {
            error.EndOfStream => return error.TestHarnessClosed,
            error.ReadFailed => return self.failure(),
        };
    }

    fn failure(self: *RecordStream) anyerror {
        return self.file_reader.err orelse error.ReadFailed;
    }
};

/// A record read off the stream (`RecordStream.next`) and parsed: `entry`
/// borrows `frame`.
pub const Received = struct {
    frame: []u8,
    entry: Entry,

    /// Parses `frame` (taking it over); null when its op is not one this
    /// build knows (the frame is freed).
    pub fn parse(allocator: std.mem.Allocator, frame: []u8) !?Received {
        errdefer allocator.free(frame);
        var reader: Reader = .{ .buffer = frame, .allocator = allocator, .version = 4 };
        const entry = try next(&reader, allocator) orelse {
            allocator.free(frame);
            return null;
        };
        return .{ .frame = frame, .entry = entry };
    }

    pub fn deinit(self: Received, allocator: std.mem.Allocator) void {
        self.entry.deinit(allocator);
        allocator.free(self.frame);
    }
};

test "every op round trips" {
    const a = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var rec = try Recorder.init(std.testing.io, a, &out.writer, driver_name);
    defer rec.deinit();

    const cause: [48]u8 = @splat(0x5A); // 48 bytes: no width is assumed
    const headers = [_]Header{
        .{ .name = "x-publisher-key", .value = "announce" },
        .{ .name = "x-kw-replay", .value = "1" },
    };
    const props: Properties = .{ .reply_to = "back", .correlation_id = "", .content_type = "application/json", .headers = &headers };
    const records = [_]Record{
        .{ .open_channel = "__rpc" },
        .{ .close_channel = "" },
        .{ .declare_ephemeral_queue = "amq.gen-1" },
        .{ .declare_durable_queue = "jobs" },
        .{ .bind = .{ .queue = null, .routing_key = "r.#", .exchange = "amq.topic", .channel = "c", .consumer_tag = "consume" } },
        .{ .bind = .{ .queue = "q", .routing_key = "", .exchange = "x", .channel = null, .consumer_tag = "t" } },
        .{ .unbind = .{ .consumer_tag = "consume", .channel = null } },
        .{ .publish = .{
            .channel = null,
            .body = "{}",
            .routing_key = "r.1",
            .exchange = "amq.topic",
            .reply_to = "back",
            .correlation_id = null,
            .expiration = 60,
            .publisher_key = "announce",
            .content_type = "application/json",
            .replay = true,
        } },
        .{ .publish = .{
            .channel = "c",
            .body = "",
            .routing_key = "",
            .exchange = "",
            .reply_to = null,
            .correlation_id = "an application's own",
            .expiration = null,
            .publisher_key = "",
            .content_type = "",
            .replay = false,
        } },
        .{ .ack = .{ .tag = 7, .channel = null } },
        .{ .ack = .{ .tag = 0xABCDEF, .channel = "c" } },
        .{ .nack = .{ .tag = 9, .requeue = true, .channel = null } },
        .{ .nack = .{ .tag = 10, .requeue = false, .channel = "c" } },
        .{ .deliver = .{ .consumer_tag = "consume", .delivery_tag = 3, .redelivered = true, .exchange = "amq.topic", .routing_key = "r.1", .body = "hi", .properties = props } },
        .{ .deliver = .{ .consumer_tag = "c", .delivery_tag = 4, .redelivered = false, .exchange = "", .routing_key = "", .body = "", .properties = .{} } },
        .{ .@"return" = .{ .span = 0x123456, .exchange = "amq.topic", .routing_key = "nowhere", .body = "lost", .properties = props } },
        .{ .@"error" = .{ .span = 1, .kind = .refused } },
        .{ .@"error" = .{ .span = 2, .kind = .timeout } },
        .{ .@"error" = .{ .span = 3, .kind = .other } },
    };
    for (records) |r| try write(&rec, &cause, r);

    var r: Reader = .{ .buffer = out.written(), .allocator = a };
    _ = try readHeader(&r);
    for (records) |want| {
        const got = (try next(&r, a)).?;
        defer got.deinit(a);
        try std.testing.expectEqualSlices(u8, &cause, got.correlation);
        try std.testing.expectEqual(want.op(), got.record.op());
        try std.testing.expectEqualDeep(want, got.record);
    }
    try std.testing.expectEqual(null, try next(&r, a));
}

test "a deliver whose header count its record can't hold is corrupt" {
    const a = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var rec = try Recorder.init(std.testing.io, a, &out.writer, driver_name);
    defer rec.deinit();
    try rec.begin(.deliver, "c");
    try rec.str("consume");
    try rec.int(u64, 1);
    try rec.int(u8, 0);
    try rec.str("x");
    try rec.str("r");
    try rec.str("b");
    try rec.strOpt(null);
    try rec.strOpt(null);
    try rec.strOpt(null);
    try rec.int(u32, std.math.maxInt(u32));
    try rec.end();

    var r: Reader = .{ .buffer = out.written(), .allocator = a };
    _ = try readHeader(&r);
    try std.testing.expectError(error.InvalidRecording, next(&r, a));
}
