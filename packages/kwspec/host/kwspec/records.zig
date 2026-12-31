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

//! The records the harness exchanges with the SUT's test clients: KWRC v4
//! frames (kw-core `src/utils/KWRC.md`, "Ops per driver") as one flat
//! `Record` for every driver, and the answers the harness writes back.
//!
//! The layouts are kw-http-client's (`recording.zig`), kw-amqp's
//! (`recording/test_records.zig`), kw-cron's (`harness.zig`) and the
//! runtime's (`control.zig`), read here with kw-core's KWRC reader and
//! writer: those packages have no module of their records alone.

const std = @import("std");
const core = @import("kw-core");
const redact = @import("redact.zig");

const CorrelationID = core.correlation.CorrelationID;

pub const Driver = enum {
    /// `:real`: the harness is a client of the SUT's listener.
    http,
    http_client,
    amqp,
    /// `:injected`: `scheduled` records come in, ticks go through the
    /// control channel.
    cron,
    control,

    pub fn parse(name: []const u8) ?Driver {
        inline for (.{ .http, .http_client, .amqp, .cron }) |d| {
            if (std.mem.eql(u8, name, wireName(d))) return d;
        }
        return null;
    }

    /// The driver's name in a recording's header.
    pub fn wireName(d: Driver) []const u8 {
        return switch (d) {
            .http => "http",
            .http_client => "http-client",
            .amqp => "amqp",
            .cron => "cron",
            .control => "control",
        };
    }
};

pub const Pair = struct {
    name: []const u8,
    value: []const u8,
    /// Of a header of the SUT's request: its route marks it secret.
    secret: bool = false,
};

/// Something a channel carried. Everything it points to lives as long as
/// the run.
pub const Record = struct {
    /// The channel's name in the spec; the driver for `control`.
    channel: []const u8,
    driver: Driver,
    /// The op's name on the wire (`request`, `publish`); `response` for the
    /// SUT's answer to a `send`, `injected` for a tick it took.
    op: []const u8,
    correlation: ?CorrelationID,
    /// The correlation id as it came, which an answer carries back.
    correlation_bytes: []const u8 = &.{},
    fields: []const Pair = &.{},
    headers: []const Pair = &.{},
    /// Whether the SUT says which of its request's headers are secret.
    secrets_told: bool = false,
    status: u16 = 0,
    body: []const u8 = "",
    /// Of a request that was forwarded, what the upstream responded, once the
    /// SUT was answered with it (`Run.passBack`).
    response: ?*const Record = null,
    /// How much of the harness's buffer it takes.
    size: usize = 0,

    pub fn field(r: *const Record, name: []const u8) ?[]const u8 {
        for (r.fields) |f| if (std.mem.eql(u8, f.name, name)) return f.value;
        return null;
    }

    pub fn header(r: *const Record, name: []const u8) ?[]const u8 {
        for (r.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        return null;
    }

    /// Whether the SUT waits for the harness's answer to it (§6.5). AMQP's
    /// calls are confirmed as they are read, so none of those does.
    pub fn synchronous(r: *const Record) bool {
        return r.driver == .http_client and std.mem.eql(u8, r.op, "request");
    }

    /// Whether it is a call of AMQP's other than a publish: the driver's own
    /// talk with its broker, and no record of the channel (§6.5).
    pub fn housekeeping(r: *const Record) bool {
        return r.driver == .amqp and !std.mem.eql(u8, r.op, "publish");
    }

    /// Whether an `on` may answer it: a request, or a publish.
    pub fn answerable(r: *const Record) bool {
        return r.synchronous() or (r.driver == .amqp and !r.housekeeping());
    }

    /// What a report says of it, on one line.
    pub fn format(r: *const Record, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{s} {s}", .{ r.channel, r.op });
        switch (r.driver) {
            .http => if (r.status != 0) try w.print(" {d}", .{r.status}),
            .http_client => {
                if (r.field("method")) |m| try w.print(" {s}", .{m});
                if (r.field("url")) |u| try w.print(" {s}", .{u});
            },
            .amqp => {
                if (r.field("exchange")) |e| try w.print(" {s}", .{e});
                if (r.field("routing-key")) |k| try w.print("/{s}", .{k});
            },
            .cron, .control => for (r.fields) |f| try w.print(" {s}={s}", .{ f.name, f.value }),
        }
        if (r.body.len > 0) try w.print(" {f}", .{redact.Start{ .text = r.body, .most = 512, .more = "..." }});
    }
};

pub const HttpClientOps = enum(u16) { unknown, request, response, @"error" };
pub const AmqpOps = enum(u16) {
    unknown,
    open_channel,
    close_channel,
    declare_ephemeral_queue,
    declare_durable_queue,
    bind,
    unbind,
    publish,
    ack,
    nack,
    deliver,
    @"return",
    @"error",
};
const CronOps = enum(u16) { unknown, scheduled, cancelled };
const ControlOps = enum(u16) { unknown, call, reply };

/// The record in `frame` (`test_client.FrameStream.next`), allocated in
/// `arena`, which `frame` must be in too; null when its op is not one the
/// harness knows.
pub fn decode(arena: std.mem.Allocator, driver: Driver, channel: []const u8, frame: []u8) !?*Record {
    return switch (driver) {
        .http => unreachable, // no fds
        .http_client => decodeAs(HttpClientOps, httpClientFields, arena, driver, channel, frame),
        .amqp => decodeAs(AmqpOps, amqpFields, arena, driver, channel, frame),
        .cron => decodeAs(CronOps, cronFields, arena, driver, channel, frame),
        .control => decodeAs(ControlOps, controlFields, arena, driver, channel, frame),
    };
}

fn decodeAs(
    comptime Ops: type,
    comptime readFields: anytype,
    arena: std.mem.Allocator,
    driver: Driver,
    channel: []const u8,
    frame: []u8,
) !?*Record {
    var r = core.test_client.frameReader(Ops, frame, arena);
    const head = try r.next() orelse return null;
    const out = try arena.create(Record);
    out.* = .{
        .channel = channel,
        .driver = driver,
        .op = @tagName(head.op),
        .correlation = correlationOf(head.correlation),
        .correlation_bytes = head.correlation,
        .size = frame.len,
    };
    var fields: Fields = .{ .arena = arena };
    try readFields(&r, head.op, out, &fields);
    out.fields = fields.list.items;
    return out;
}

pub const Fields = struct {
    arena: std.mem.Allocator,
    list: std.ArrayList(Pair) = .empty,

    pub fn add(f: *Fields, name: []const u8, value: ?[]const u8) !void {
        if (value) |v| try f.list.append(f.arena, .{ .name = name, .value = v });
    }

    fn number(f: *Fields, name: []const u8, value: anytype) !void {
        try f.add(name, try f.arena.print("{d}", .{value}));
    }

    /// The path and the query of `url`, still encoded.
    pub fn addPath(f: *Fields, url: []const u8) !void {
        const uri = std.Uri.parse(url) catch return error.InvalidRecording;
        try f.add("path", switch (uri.path) {
            .raw, .percent_encoded => |p| if (p.len == 0) "/" else p,
        });
        if (uri.query) |q| try f.add("query", switch (q) {
            .raw, .percent_encoded => |text| text,
        });
    }
};

fn httpClientFields(r: anytype, op: HttpClientOps, out: *Record, fields: *Fields) !void {
    if (op != .request) return error.UnexpectedRecord; // the harness's own ops
    try fields.add("method", try r.str());
    const url = try r.str();
    try fields.add("url", url);
    try fields.addPath(url);
    const count = try r.int(u32);
    var headers: std.ArrayList(Pair) = .empty;
    for (0..count) |_| {
        const name = try r.str();
        _ = try r.int(u8); // redacted: a test client's never is
        try headers.append(fields.arena, .{ .name = name, .value = try r.str() });
    }
    out.headers = headers.items;
    out.body = try r.strOpt() orelse "";
    try fields.add("route", try r.str());
    if (r.point == r.record_end.?) return; // an older kw-http-client
    const secrets = try r.str();
    if (secrets.len != count) return error.InvalidRecording;
    for (headers.items, secrets) |*h, secret| h.secret = secret != 0;
    out.secrets_told = true;
}

fn amqpFields(r: anytype, op: AmqpOps, out: *Record, fields: *Fields) !void {
    switch (op) {
        .open_channel, .close_channel => try fields.add("channel", try r.str()),
        .declare_ephemeral_queue, .declare_durable_queue => try fields.add("queue", try r.str()),
        .bind => {
            try fields.add("queue", try r.strOpt());
            try fields.add("routing-key", try r.str());
            try fields.add("exchange", try r.str());
            try fields.add("channel", try r.strOpt());
            try fields.add("consumer-tag", try r.str());
        },
        .unbind => {
            try fields.add("consumer-tag", try r.str());
            try fields.add("channel", try r.strOpt());
        },
        .publish => {
            try fields.add("channel", try r.strOpt());
            out.body = try r.str();
            try fields.add("routing-key", try r.str());
            try fields.add("exchange", try r.str());
            try fields.add("reply-to", try r.strOpt());
            try fields.add("correlation-id", try r.strOpt());
            if (try r.intOpt(u64)) |ms| try fields.number("expiration", ms);
            try fields.add("publisher-key", try r.str());
            try fields.add("content-type", try r.str());
        },
        .ack, .nack => try fields.number("delivery-tag", try r.int(u64)),
        .unknown, .deliver, .@"return", .@"error" => return error.UnexpectedRecord,
    }
}

fn cronFields(r: anytype, op: CronOps, _: *Record, fields: *Fields) !void {
    if (op == .unknown) return error.UnexpectedRecord;
    try fields.add("job-id", try r.str());
    if (op == .cancelled) return;
    try fields.add("route", try r.str());
    if (try r.intOpt(i64)) |s| try fields.number("delay", s);
    try fields.number("deadline", try r.int(i64));
}

fn controlFields(r: anytype, op: ControlOps, _: *Record, fields: *Fields) !void {
    if (op != .reply) return error.UnexpectedRecord;
    _ = try r.int(u64); // the span: calls are made one at a time
    try fields.add("outcome", try r.str());
    const count = try r.int(u32);
    for (0..count) |_| try fields.add("value", try r.str());
}

/// A correlation id of this build's width, and set.
pub fn correlationOf(bytes: []const u8) ?CorrelationID {
    if (bytes.len != 32) return null;
    const id = CorrelationID.fromBytes(bytes[0..32].*);
    return if (id.isUnset()) null else id;
}

/// The harness's side of one fd: a recording it writes, a record at a time.
pub fn Outbound(comptime Ops: type) type {
    return struct {
        const Self = @This();

        writer: std.Io.File.Writer,
        buffer: [4096]u8,
        recorder: core.recorder.Recorder(Ops),
        /// Of `Broker`: the task that reads the SUT's calls confirms them,
        /// while the spec's thread delivers.
        mutex: std.Io.Mutex,

        /// Initialises in place, and writes the recording's header.
        pub fn init(self: *Self, io: std.Io, gpa: std.mem.Allocator, file: std.Io.File, driver: Driver) !void {
            self.mutex = .init;
            self.writer = file.writerStreaming(io, &self.buffer);
            self.recorder = try .init(io, gpa, &self.writer.interface, driver.wireName());
            errdefer self.recorder.deinit();
            try self.writer.interface.flush();
        }

        pub fn deinit(self: *Self) void {
            self.recorder.deinit();
        }

        fn flush(self: *Self) !void {
            try self.recorder.end();
            try self.writer.interface.flush();
        }
    };
}

pub const Upstream = Outbound(HttpClientOps);
pub const Broker = Outbound(AmqpOps);
pub const Control = Outbound(ControlOps);

/// The span an answer to `r` names.
fn spanOf(r: *const Record) error{NoCorrelation}!u64 {
    return (r.correlation orelse return error.NoCorrelation).span_id;
}

/// Answers the request `r`.
pub fn respond(out: *Upstream, r: *const Record, status: u16, headers: []const Pair, body: []const u8) !void {
    const rec = &out.recorder;
    try rec.begin(.response, r.correlation_bytes);
    try rec.int(u64, try spanOf(r));
    try rec.int(u16, status);
    try rec.int(u32, @intCast(headers.len));
    for (headers) |h| {
        try rec.str(h.name);
        try rec.int(u8, 0);
        try rec.str(h.value);
    }
    try rec.str(body);
    try out.flush();
}

/// Confirms the call `r`, when it is one a broker answers.
pub fn confirm(out: *Broker, r: *const Record) !void {
    if (std.mem.eql(u8, r.op, "ack") or std.mem.eql(u8, r.op, "nack")) return;
    out.mutex.lockUncancelable(out.recorder.io);
    defer out.mutex.unlock(out.recorder.io);
    const rec = &out.recorder;
    try rec.begin(.ack, r.correlation_bytes);
    try rec.int(u64, try spanOf(r));
    try rec.strOpt(null);
    try out.flush();
}

/// A message the harness has for a consumer of the SUT.
pub const Message = struct {
    channel: []const u8,
    /// The trace it is in, and the id as its record carries it.
    correlation: ?CorrelationID,
    correlation_bytes: []const u8,
    exchange: []const u8,
    /// Null of an answer to a publish that has no reply-to.
    routing_key: ?[]const u8,
    reply_to: ?[]const u8 = null,
    /// Its own `correlation_id` property.
    correlation_id: ?[]const u8,
    body: []const u8,
};

/// `m` as a record, all of it copied to `arena`.
pub fn messageOf(arena: std.mem.Allocator, m: Message) !*Record {
    var fields: Fields = .{ .arena = arena };
    try fields.add("exchange", try arena.dupe(u8, m.exchange));
    for ([_]struct { []const u8, ?[]const u8 }{
        .{ "routing-key", m.routing_key },
        .{ "reply-to", m.reply_to },
        .{ "correlation-id", m.correlation_id },
    }) |property| if (property[1]) |value| try fields.add(property[0], try arena.dupe(u8, value));
    const out = try arena.create(Record);
    out.* = .{
        .channel = try arena.dupe(u8, m.channel),
        .driver = .amqp,
        .op = "deliver",
        .correlation = m.correlation,
        .correlation_bytes = try arena.dupe(u8, m.correlation_bytes),
        .fields = fields.list.items,
        .body = try arena.dupe(u8, m.body),
    };
    return out;
}

/// The message that answers the publish `r` with `body`, as a `reply` route of
/// kw-amqp does: in its trace, to its reply-to on its exchange, and with its
/// `correlation_id` property.
pub fn replyTo(arena: std.mem.Allocator, r: *const Record, body: []const u8) !*Record {
    return messageOf(arena, .{
        .channel = r.channel,
        .correlation = r.correlation,
        .correlation_bytes = r.correlation_bytes,
        .exchange = r.field("exchange") orelse "",
        .routing_key = r.field("reply-to"),
        .correlation_id = r.field("correlation-id"),
        .body = body,
    });
}

/// Whether the publish `r` of the SUT's is the response to the message `m`: to
/// its reply-to on its exchange and in its trace, as `replyTo` has it. One in no
/// trace may be anyone's.
pub fn responds(r: *const Record, m: *const Record) bool {
    if (!std.mem.eql(u8, r.op, "publish") or !std.mem.eql(u8, r.channel, m.channel)) return false;
    const reply_to = m.field("reply-to") orelse return false;
    const correlation = r.correlation orelse return false;
    return std.mem.eql(u8, r.field("routing-key").?, reply_to) and
        std.mem.eql(u8, r.field("exchange").?, m.field("exchange").?) and
        correlation.sameTrace(m.correlation.?);
}

/// Whether a broker gives a message to a consumer.
pub const Takes = enum { yes, no, unknown };

/// How the exchanges whose type is known route: the broker's own, and the one
/// that kw-amqp declares. A headers exchange gives a binding without arguments
/// every message, as a fanout one does, and kw-amqp binds with none.
const routing = std.StaticStringMap(enum { direct, topic, all }).initComptime(.{
    .{ "amq.direct", .direct },
    .{ "amq.topic", .topic },
    .{ "amq.fanout", .all },
    .{ "amq.headers", .all },
    .{ "amq.match", .all },
    .{ "kw.grave", .all },
});

/// Whether a broker gives the message `m` to the consumer whose `bind` is
/// `consumer`. A `bind` does not say of what type its exchange is. When that is
/// not known, a binding that is the key takes the message whatever the type,
/// and any other may: a fanout exchange looks at no key.
pub fn takes(consumer: *const Record, m: *const Record) Takes {
    const exchange = m.field("exchange").?;
    const key = m.field("routing-key") orelse return .no;
    if (!std.mem.eql(u8, consumer.channel, m.channel) or !std.mem.eql(u8, consumer.field("exchange").?, exchange)) return .no;
    const binding = consumer.field("routing-key").?;
    const equal = std.mem.eql(u8, binding, key);
    const known = routing.get(exchange) orelse return if (equal) .yes else .unknown;
    return if (switch (known) {
        .direct => equal,
        .topic => topicTakes(binding, key),
        .all => true,
    }) .yes else .no;
}

/// Whether the topic `pattern` takes `key`: words with dots between them, of
/// which `*` is any one and `#` any number, none too.
fn topicTakes(pattern: ?[]const u8, key: ?[]const u8) bool {
    const p = pattern orelse return key == null;
    const word, const rest = if (std.mem.cutScalar(u8, p, '.')) |cut| .{ cut[0], @as(?[]const u8, cut[1]) } else .{ p, null };
    const first, const after = if (key) |k| (if (std.mem.cutScalar(u8, k, '.')) |cut| .{ cut[0], @as(?[]const u8, cut[1]) } else .{ k, null }) else {
        return std.mem.eql(u8, word, "#") and topicTakes(rest, null);
    };
    if (std.mem.eql(u8, word, "#")) return topicTakes(rest, key) or topicTakes(pattern, after);
    return (std.mem.eql(u8, word, "*") or std.mem.eql(u8, word, first)) and topicTakes(rest, after);
}

/// Delivers the message `m` as `tag` to the consumer whose `bind` is
/// `consumer`. Its body is JSON.
pub fn deliver(out: *Broker, m: *const Record, consumer: *const Record, tag: u64) !void {
    out.mutex.lockUncancelable(out.recorder.io);
    defer out.mutex.unlock(out.recorder.io);
    const rec = &out.recorder;
    try rec.begin(.deliver, m.correlation_bytes);
    try rec.str(consumer.field("consumer-tag").?);
    try rec.int(u64, tag);
    try rec.int(u8, 0); // redelivered
    try rec.str(m.field("exchange").?);
    try rec.str(m.field("routing-key").?);
    try rec.str(m.body);
    try rec.strOpt(m.field("reply-to"));
    try rec.strOpt(m.field("correlation-id"));
    try rec.strOpt("application/json");
    try rec.int(u32, 0); // headers
    try out.flush();
}

/// `inject DRIVER EVENT` in the trace of `id`.
pub fn inject(out: *Control, id: CorrelationID, driver: []const u8, event: []const u8) !void {
    const rec = &out.recorder;
    const bytes = id.toBytes();
    try rec.begin(.call, &bytes);
    try rec.str("inject");
    try rec.int(u32, 2);
    try rec.str(driver);
    try rec.str(event);
    try out.flush();
}

// ---------------------------------------------------------------------------

const testing = std.testing;

/// One record written with `Ops`, without the recording's header.
fn testFrame(arena: std.mem.Allocator, comptime Ops: type, op: Ops, id: []const u8, comptime writeFields: anytype) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    var rec = try core.recorder.Recorder(Ops).init(testing.io, arena, &aw.writer, "test");
    aw.clearRetainingCapacity();
    try rec.begin(op, id);
    try writeFields(&rec);
    try rec.end();
    return aw.written();
}

test "a request's URL is split, its headers and body read; a publish's fields are named" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const id = CorrelationID.newSyntheticRoot(testing.io, 0, 1).toBytes();

    const request = (try decode(arena, .http_client, "upstream", try testFrame(arena, HttpClientOps, .request, &id, struct {
        fn write(rec: anytype) !void {
            try rec.str("GET");
            try rec.str("http://127.0.0.1:2001/price?item=blue%20mug");
            try rec.int(u32, 1);
            try rec.str("X-A");
            try rec.int(u8, 0);
            try rec.str("1");
            try rec.strOpt(null);
            try rec.str("price");
        }
    }.write))).?;
    try testing.expectEqualStrings("/price", request.field("path").?);
    try testing.expectEqualStrings("item=blue%20mug", request.field("query").?);
    try testing.expectEqualStrings("1", request.header("x-a").?);
    try testing.expectEqual(null, request.field("nothing"));
    try testing.expect(request.synchronous());
    try testing.expectEqualSlices(u8, &id, request.correlation_bytes);

    const publish = (try decode(arena, .amqp, "amqp", try testFrame(arena, AmqpOps, .publish, &id, struct {
        fn write(rec: anytype) !void {
            try rec.strOpt(null);
            try rec.str("{\"n\":1}");
            try rec.str("sut.heartbeat");
            try rec.str("amq.direct");
            try rec.strOpt("back");
            try rec.strOpt(null);
            try rec.intOpt(u64, 15);
            try rec.str("key");
            try rec.str("application/json");
            try rec.int(u8, 0);
        }
    }.write))).?;
    try testing.expectEqualStrings("{\"n\":1}", publish.body);
    try testing.expectEqualStrings("back", publish.field("reply-to").?);
    try testing.expectEqual(null, publish.field("correlation-id"));
    try testing.expectEqualStrings("15", publish.field("expiration").?);
    try testing.expect(!publish.synchronous());
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("amqp publish amq.direct/sut.heartbeat {\"n\":1}", try std.fmt.bufPrint(&buf, "{f}", .{publish}));
}

test "a record cut inside its fields, or of an op the SUT does not send, is refused" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const id = CorrelationID.newSyntheticRoot(testing.io, 0, 1).toBytes();
    const cut = try testFrame(arena, HttpClientOps, .request, &id, struct {
        fn write(rec: anytype) !void {
            try rec.str("GET");
        }
    }.write);
    try testing.expectError(error.InvalidRecording, decode(arena, .http_client, "upstream", cut));
    const own = try testFrame(arena, AmqpOps, .deliver, &id, struct {
        fn write(_: anytype) !void {}
    }.write);
    try testing.expectError(error.UnexpectedRecord, decode(arena, .amqp, "amqp", own));
}

test "a message goes to the consumers a broker would give it to" {
    for ([_]struct { []const u8, []const u8, []const u8, Takes }{
        .{ "amq.direct", "a.b", "a.b", .yes },
        .{ "amq.direct", "a.b", "a.c", .no },
        // No patterns there.
        .{ "amq.direct", "a.*", "a.b", .no },
        .{ "amq.direct", "#", "a.b", .no },
        .{ "amq.fanout", "a", "b", .yes },
        .{ "amq.topic", "a.b", "a.b", .yes },
        .{ "amq.topic", "a.b", "a", .no },
        .{ "amq.topic", "a", "a.b", .no },
        .{ "amq.topic", "a.*", "a.b", .yes },
        .{ "amq.topic", "a.*", "a", .no },
        .{ "amq.topic", "a.*", "a.b.c", .no },
        .{ "amq.topic", "*.b", "a.b", .yes },
        .{ "amq.topic", "a.#", "a", .yes },
        .{ "amq.topic", "a.#", "a.b.c", .yes },
        .{ "amq.topic", "a.#", "b.c", .no },
        .{ "amq.topic", "#.c", "a.b.c", .yes },
        .{ "amq.topic", "#.c", "a.b", .no },
        .{ "amq.topic", "a.#.c.#", "a.b.c.d", .yes },
        .{ "amq.topic", "#", "", .yes },
        // Headers exchanges, bound without arguments.
        .{ "amq.headers", "a", "b", .yes },
        .{ "amq.match", "a", "b", .yes },
        .{ "kw.grave", "a", "b", .yes },
        // One of the application's own, of whatever type.
        .{ "orders", "sales.invoice", "sales.invoice", .yes },
        .{ "orders", "sales.*", "sales.*", .yes },
        .{ "orders", "sales.*", "sales.invoice", .unknown },
        .{ "orders", "#", "sales.invoice", .unknown },
        .{ "orders", "sales.*", "sales", .unknown },
        .{ "orders", "sales.order", "sales.invoice", .unknown },
    }) |case| {
        const exchange, const binding, const key, const want = case;
        const consumer: Record = .{ .channel = "amqp", .driver = .amqp, .op = "bind", .correlation = null, .fields = &.{ .{ .name = "routing-key", .value = binding }, .{ .name = "exchange", .value = exchange } } };
        var m: Record = .{ .channel = "amqp", .driver = .amqp, .op = "deliver", .correlation = null, .fields = &.{ .{ .name = "exchange", .value = exchange }, .{ .name = "routing-key", .value = key } } };
        errdefer std.debug.print("{s}: {s} takes {s}?\n", .{ exchange, binding, key });
        try testing.expectEqual(want, takes(&consumer, &m));
        m.channel = "other";
        try testing.expectEqual(.no, takes(&consumer, &m));
        m.channel = "amqp";
        m.fields = &.{ .{ .name = "exchange", .value = "x" }, .{ .name = "routing-key", .value = key } };
        try testing.expectEqual(.no, takes(&consumer, &m));
        // An answer to a publish that has no reply-to.
        m.fields = &.{.{ .name = "exchange", .value = exchange }};
        try testing.expectEqual(.no, takes(&consumer, &m));
    }
}

test "an answer is these bytes" {
    const pipe = try core.test_client.testPipe();
    defer pipe[0].close(testing.io);
    const id = CorrelationID.fromBytes(@as([32]u8, "0123456789abcdefghijklmnopqrstuv".*));
    {
        defer pipe[1].close(testing.io);
        var out: Upstream = undefined;
        try out.init(testing.io, testing.allocator, pipe[1], .http_client);
        defer out.deinit();
        const request: Record = .{ .channel = "idp", .driver = .http_client, .op = "request", .correlation = id, .correlation_bytes = "0123456789abcdefghijklmnopqrstuv" };
        try respond(&out, &request, 200, &.{.{ .name = "content-type", .value = "application/json" }}, "{}");
    }
    var reader = pipe[0].readerStreaming(testing.io, &.{});
    const bytes = try reader.interface.allocRemaining(testing.allocator, .unlimited);
    defer testing.allocator.free(bytes);
    // After the recording's header, which has the time.
    var hex: [512]u8 = undefined;
    try testing.expectEqualStrings("5c000000020020303132333435363738396162636465666768696a6b6c6d6e6f707172737475767675740000000000c80001" ++
        "0000000c000000636f6e74656e742d7479706500100000006170706c69636174696f6e2f6a736f6e020000007b7defb2400d", try std.mem.print(&hex, "{x}", .{bytes["KWRC".len + 1 + 8 + 2 + "http-client".len ..]}));
}
