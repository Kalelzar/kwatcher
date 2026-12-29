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

//! App tests of the test-client build: the whole app in this process, on its
//! sample config. The test plays the upstream and the broker over their KWRC
//! fd pairs, sends HTTP over loopback and fires cron through the control
//! channel.

const builtin = @import("builtin");
const std = @import("std");
const core = @import("kw-core");
const kwatcher = @import("kwatcher");
const amqp = @import("kw-amqp");
const client = @import("kw-http-client");
const kwev = @import("kw-kwev");
/// The records of kwspec's harness.
const records = @import("kwspec-records");
/// `exe`: the test-client build of the app, for the tests that spawn it.
const sut_options = @import("sut_options");
const sut = @import("main.zig");

const tc = core.test_client;
const CorrelationID = core.correlation.CorrelationID;
const recording = client.recording;
const testing = std.testing;
const io = testing.io;
const a = testing.allocator;

comptime {
    if (!kwatcher.control.enabled) @compileError("the app tests are of the test-client build");
}

/// How long "no more" is waited for.
const quiet: std.Io.Duration = .fromMilliseconds(500);

/// The far side of every mount. Two tasks play the upstream (each request
/// gets `answer`) and the broker (every call it answers is acknowledged), and
/// keep what the app sent them.
const Harness = struct {
    port: u16,
    control: kwatcher.control.Harness,
    upstream: client.test_transport.TestHarness,
    broker: amqp.Client.Test.TestHarness,
    /// What cron announces (`[1]` is the app's end), and its input, which it
    /// never reads (`[0]` is the app's end).
    cron_out: [2]std.Io.File,
    cron_in: [2]std.Io.File,

    mutex: std.Io.Mutex = .init,
    answer: Answer = .{ .response = .{ .ok, "{\"price\":1250}" } },
    requests: std.ArrayList(client.test_transport.Received) = .empty,
    publishes: std.ArrayList(BrokerCall) = .empty,
    /// How many deliveries the app acked.
    acked: usize = 0,

    /// A record the broker's harness received (kw-amqp doesn't export it).
    const BrokerCall = @typeInfo(@typeInfo(@TypeOf(amqp.Client.Test.TestHarness.next)).@"fn".return_type.?).error_union.payload;

    const Answer = union(enum) {
        response: struct { std.http.Status, []const u8 },
        @"error": recording.ErrorKind,
    };

    fn init(self: *Harness) !void {
        self.* = .{
            .port = try freePort(),
            .control = undefined,
            .upstream = undefined,
            .broker = undefined,
            .cron_out = try tc.testPipe(),
            .cron_in = try tc.testPipe(),
        };
        try self.control.init(io, a);
        try self.upstream.init(io, a);
        try self.broker.init(io, a);
    }

    fn deinit(self: *Harness) void {
        for (self.requests.items) |r| r.deinit(a);
        self.requests.deinit(a);
        for (self.publishes.items) |p| p.deinit(a);
        self.publishes.deinit(a);
        self.cron_out[0].close(io);
        self.cron_in[1].close(io);
        self.broker.deinit();
        self.upstream.deinit();
        self.control.deinit();
    }

    fn environ(self: *Harness, map: *std.process.Environ.Map) !void {
        var buf: [64]u8 = undefined;
        try map.put(tc.control_env, try self.control.fdsValue(&buf));
        try map.put("KW_TEST_CLIENT_UPSTREAM", try self.upstream.fdsValue(&buf));
        try map.put("KW_TEST_CLIENT_AMQP", try self.broker.fdsValue(&buf));
        try map.put("KW_TEST_CLIENT_CRON", try tc.fdsValue(&buf, self.cron_in[0], self.cron_out[1]));
    }

    fn setAnswer(self: *Harness, answer: Answer) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.answer = answer;
    }

    /// The upstream, until the app closes its fds.
    fn playUpstream(self: *Harness) anyerror!void {
        while (true) {
            const request = self.upstream.request() catch |err| return ended(err);
            const span = try client.test_transport.TestHarness.spanOf(request);
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            {
                errdefer request.deinit(a);
                try self.requests.append(a, request);
            }
            try self.upstream.answer(request, switch (self.answer) {
                .response => |r| .{ .response = .{ .span = span, .status = r[0], .headers = &.{}, .body = r[1] } },
                .@"error" => |kind| .{ .@"error" = .{ .span = span, .kind = kind } },
            });
        }
    }

    /// The broker, until the app closes its fds.
    fn playBroker(self: *Harness) anyerror!void {
        while (true) {
            const call = self.broker.next() catch |err| return ended(err);
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            errdefer call.deinit(a);
            switch (call.entry.record) {
                // A consumer's: a broker answers neither.
                .ack, .nack => |_, op| {
                    if (op == .ack) self.acked += 1;
                    call.deinit(a);
                },
                .publish => {
                    try self.broker.ack(call);
                    try self.publishes.append(a, call);
                },
                else => {
                    try self.broker.ack(call);
                    call.deinit(a);
                },
            }
        }
    }

    /// Delivers `body` to the consumer `tag`, in the trace of `correlation`.
    /// It waits in the app until the consumer is bound.
    fn deliver(self: *Harness, correlation: []const u8, tag: []const u8, routing_key: []const u8, body: []const u8, reply_to: ?[]const u8) !void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        try self.broker.send(correlation, .{ .deliver = .{
            .consumer_tag = tag,
            .delivery_tag = 1,
            .redelivered = false,
            .exchange = "amq.direct",
            .routing_key = routing_key,
            .body = body,
            .properties = .{ .reply_to = reply_to, .content_type = "application/json" },
        } });
    }

    /// Waits up to 5 s for the app to ack what `deliver` gave it.
    fn expectAcked(self: *Harness) !void {
        for (0..500) |_| {
            {
                self.mutex.lockUncancelable(io);
                defer self.mutex.unlock(io);
                if (self.acked == 1) return;
            }
            try io.sleep(.fromMilliseconds(10), .awake);
        }
        return error.NotAcked;
    }

    fn ended(err: anyerror) anyerror!void {
        return switch (err) {
            error.EndOfStream, error.TestHarnessClosed => {},
            else => err,
        };
    }

    /// Waits up to 5 s for the `n`th publish, then `quiet` for more: the
    /// last of exactly `n`.
    fn lastPublish(self: *Harness, n: usize) !BrokerCall {
        for (0..500) |_| {
            if (self.count(.publishes) >= n) break;
            try io.sleep(.fromMilliseconds(10), .awake);
        }
        try io.sleep(quiet, .awake);
        try testing.expectEqual(n, self.count(.publishes));
        return self.publishes.items[n - 1];
    }

    fn count(self: *Harness, comptime what: enum { requests, publishes }) usize {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return @field(self, @tagName(what)).items.len;
    }

    /// `POST /orders` in the trace `id`; expects the answer.
    fn order(self: *Harness, id: CorrelationID, body: []const u8, status: std.http.Status, answer: []const u8) !void {
        var url_buf: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/orders", .{self.port});
        var id_buf: [128]u8 = undefined;
        const id_text = try std.fmt.bufPrint(&id_buf, "{f}", .{id});

        var http: std.http.Client = .{ .allocator = a, .io = io };
        defer http.deinit();
        var got: std.Io.Writer.Allocating = .init(a);
        defer got.deinit();
        // The app may still be starting: a refused connection is retried.
        const result = for (0..100) |_| {
            break http.fetch(.{
                .location = .{ .url = url },
                .method = .POST,
                .payload = body,
                .keep_alive = false,
                .extra_headers = &.{.{ .name = "x-correlation-id", .value = id_text }},
                .response_writer = &got.writer,
            }) catch |err| switch (err) {
                error.ConnectionRefused => {
                    try io.sleep(.fromMilliseconds(50), .awake);
                    continue;
                },
                else => return err,
            };
        } else return error.AppNotListening;
        try testing.expectEqualStrings(answer, got.written());
        try testing.expectEqual(status, result.status);
    }
};

/// A port nothing listens on (until someone else takes it).
fn freePort() !u16 {
    const any: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try any.listen(io, .{});
    defer listener.deinit(io);
    return listener.socket.address.getPort();
}

/// A new trace, as a harness roots one.
fn newTrace(comptime name: []const u8) CorrelationID {
    return .newSyntheticRoot(io, 0, CorrelationID.hash("harness:" ++ name));
}

/// Whether `bytes`, a record's correlation id, is in the trace of `id`,
/// synthetic flag included.
fn expectTrace(id: CorrelationID, bytes: []const u8) !void {
    const got = kwatcher.control.correlationOf(bytes) orelse return error.NoCorrelation;
    try testing.expect(got.sameTrace(id));
    try testing.expect(got.isSynthetic());
}

/// The same for an id as text: a header's or a message property's.
fn expectTraceText(id: CorrelationID, text: ?[]const u8) !void {
    const got = CorrelationID.parse(text orelse return error.NoCorrelation) orelse return error.NoCorrelation;
    try expectTrace(id, &got.toBytes());
}

/// Runs the app on its sample config (its own port, files in a temporary
/// directory) and `play` against it, then stops it.
fn run(comptime play: fn (*Harness) anyerror!void) !void {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);

    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var environ: std.process.Environ.Map = .init(a);
    defer environ.deinit();
    try h.environ(&environ);

    const sample = try std.json.parseFromSlice(sut.Config, a, sut.sample_config, .{});
    defer sample.deinit();
    var config = sample.value;
    config.server.kwev.base_dir = dir;
    config.driver.amqp.config.recording_dir = dir;
    config.driver.public.port = h.port;

    var upstream = try io.concurrent(Harness.playUpstream, .{&h});
    defer finish(&upstream) catch {};
    var broker = try io.concurrent(Harness.playBroker, .{&h});
    defer finish(&broker) catch {};

    const Runner = struct {
        harness: *Harness,

        pub fn run(self: @This(), server: anytype) !void {
            const start = struct {
                fn start(s: @TypeOf(server)) anyerror!void {
                    try s.start();
                }
            }.start;
            var serving = try io.concurrent(start, .{server});
            const played = play(self.harness);
            server.stop();
            const served = serving.await(io);
            try played;
            try served;
        }
    };
    try sut.serve(a, io, &environ, config, Runner{ .harness = &h });

    // The app is gone; neither far side saw a broken record.
    try finish(&upstream);
    try finish(&broker);
}

/// Ends a far side's task. An app that ended before its consumer connected never
/// opened its AMQP fds, so it didn't close them either: the broker is still
/// reading.
fn finish(task: *std.Io.Future(anyerror!void)) !void {
    task.cancel(io) catch |err| if (err != error.Canceled) return err;
}

test "an order is priced upstream, published once and answered 201, all in the request's trace" {
    try run(struct {
        fn play(h: *Harness) anyerror!void {
            const id = newTrace("order");
            try h.order(id, "{\"item\":\"blue mug\",\"qty\":3}", .created, "{\"item\":\"blue mug\",\"qty\":3,\"total\":3750}");

            const published = try h.lastPublish(1);
            const p = published.entry.record.publish;
            try testing.expectEqualStrings("amq.direct", p.exchange);
            try testing.expectEqualStrings("orders.priced", p.routing_key);
            try testing.expectEqualStrings("application/json", p.content_type);
            try testing.expectEqualStrings("{\"item\":\"blue mug\",\"qty\":3,\"total\":3750}", p.body);
            try expectTrace(id, published.entry.correlation);
            try expectTraceText(id, p.correlation_id);

            try testing.expectEqual(1, h.count(.requests));
            const request = h.requests.items[0];
            const r = request.entry.record.request;
            try testing.expectEqual(std.http.Method.GET, r.method);
            try testing.expectEqualStrings("http://127.0.0.1:2001/price?item=blue%20mug", r.url);
            try expectTrace(id, request.entry.correlation);
            const header = for (r.headers) |header| {
                if (std.ascii.eqlIgnoreCase(header.name, "x-correlation-id")) break header.value;
            } else null;
            try expectTraceText(id, header);
        }
    }.play);
}

test "a total over u64 is answered and published exactly" {
    try run(struct {
        fn play(h: *Harness) anyerror!void {
            h.setAnswer(.{ .response = .{ .ok, "{\"price\":18446744073709551615}" } });
            const orders = [_]struct { []const u8, []const u8 }{
                .{ "{\"item\":\"mug\",\"qty\":3}", "{\"item\":\"mug\",\"qty\":3,\"total\":55340232221128654845}" },
                .{ "{\"item\":\"mug\",\"qty\":4294967295}", "{\"item\":\"mug\",\"qty\":4294967295,\"total\":79228162495817593515539431425}" },
            };
            for (orders, 1..) |order, n| {
                try h.order(newTrace("wide"), order[0], .created, order[1]);
                const published = try h.lastPublish(n);
                try testing.expectEqualStrings(order[1], published.entry.record.publish.body);
            }
        }
    }.play);
}

test "an upstream that gives no price is answered 502, with nothing published" {
    try run(struct {
        fn play(h: *Harness) anyerror!void {
            const answers = [_]Harness.Answer{
                .{ .response = .{ .internal_server_error, "{\"price\":1250}" } },
                .{ .response = .{ .found, "{\"price\":1250}" } },
                .{ .response = .{ .ok, "not json" } },
                .{ .response = .{ .ok, "{\"cost\":1250}" } },
                .{ .response = .{ .ok, "{\"price\":\"1250\"}" } },
                .{ .response = .{ .ok, "{\"price\":12.5}" } },
                .{ .response = .{ .ok, "{\"price\":-1}" } },
                .{ .response = .{ .ok, "{\"price\":18446744073709551616}" } },
                // An `f128` rounds it into range.
                .{ .response = .{ .ok, "{\"price\":18446744073709551615.0000000000000001}" } },
                .{ .response = .{ .ok, "{\"price\":1250.0}" } },
                .{ .@"error" = .refused },
            };
            for (answers, 1..) |answer, n| {
                h.setAnswer(answer);
                try h.order(newTrace("unpriced"), "{\"item\":\"mug\",\"qty\":3}", .bad_gateway, "{\"error\":\"upstream\"}");
                try testing.expectEqual(n, h.count(.requests));
            }
            try io.sleep(quiet, .awake);
            try testing.expectEqual(0, h.count(.publishes));
        }
    }.play);
}

test "a bad body is answered 400, with no upstream call and nothing published" {
    try run(struct {
        fn play(h: *Harness) anyerror!void {
            const bodies = [_][]const u8{
                "",
                "not json",
                "{\"item\":\"mug\"}",
                "{\"item\":7,\"qty\":3}",
                "{\"item\":[109,117,103],\"qty\":3}",
                "{\"item\":\"mug\",\"qty\":\"3\"}",
                "{\"item\":\"mug\",\"qty\":3.5}",
                // An `f128` rounds it to 3.
                "{\"item\":\"mug\",\"qty\":3.00000000000000000000000000000000000000001}",
                "{\"item\":\"mug\",\"qty\":3e0}",
                "{\"item\":\"mug\",\"qty\":-1}",
                "{\"item\":\"mug\",\"qty\":4294967296}",
            };
            for (bodies) |body| try h.order(newTrace("bad"), body, .bad_request, "{\"error\":\"body\"}");
            try io.sleep(quiet, .awake);
            try testing.expectEqual(0, h.count(.requests));
            try testing.expectEqual(0, h.count(.publishes));
        }
    }.play);
}

test "an injected heartbeat tick publishes one heartbeat in the injected trace" {
    try run(struct {
        fn play(h: *Harness) anyerror!void {
            const id = newTrace("tick");
            try testing.expectEqual(kwatcher.control.Outcome.ok, try h.control.inject("cron", "tick:heartbeat", id));

            const published = try h.lastPublish(1);
            const p = published.entry.record.publish;
            try testing.expectEqualStrings("amq.direct", p.exchange);
            try testing.expectEqualStrings("sut.heartbeat", p.routing_key);
            try testing.expectEqualStrings("{\"n\":1}", p.body);
            try expectTrace(id, published.entry.correlation);
            try expectTraceText(id, p.correlation_id);
            try testing.expectEqual(0, h.count(.requests));
        }
    }.play);
}

test "a request for a quote is priced upstream and answered once on its reply_to, in the delivery's trace" {
    try run(struct {
        fn play(h: *Harness) anyerror!void {
            const id = newTrace("quote");
            try h.deliver(&id.toBytes(), "quote", "orders.quote", "{\"item\":\"mug\",\"qty\":3}", "quotes.back");
            const published = try h.lastPublish(1);
            const p = published.entry.record.publish;
            try testing.expectEqualStrings("amq.direct", p.exchange);
            try testing.expectEqualStrings("quotes.back", p.routing_key);
            try testing.expectEqualStrings("{\"item\":\"mug\",\"qty\":3,\"total\":3750}", p.body);
            try expectTrace(id, published.entry.correlation);
            try testing.expectEqual(1, h.count(.requests));
            try h.expectAcked();
        }
    }.play);
}

test "a stock check asks for the stock, and a low one in the answer is published, all in the tick's trace" {
    for ([_]struct { []const u8, ?[]const u8 }{
        .{ "{\"item\":\"mug\",\"left\":4}", "{\"item\":\"mug\",\"left\":4}" },
        .{ "{\"item\":\"mug\",\"left\":5}", null },
    }) |case| {
        const Case = struct {
            var answer: []const u8 = undefined;
            var low: ?[]const u8 = undefined;

            fn play(h: *Harness) anyerror!void {
                const id = newTrace("stock");
                try testing.expectEqual(kwatcher.control.Outcome.ok, try h.control.inject("cron", "tick:stock_check", id));
                const asked = try h.lastPublish(1);
                const p = asked.entry.record.publish;
                try testing.expectEqualStrings("amq.direct", p.exchange);
                try testing.expectEqualStrings("stock.ask", p.routing_key);
                try testing.expectEqualStrings("sut.stock", p.reply_to.?);
                try testing.expectEqualStrings("{\"item\":\"mug\"}", p.body);
                try expectTrace(id, asked.entry.correlation);

                try h.deliver(asked.entry.correlation, "stock", p.reply_to.?, answer, null);
                try h.expectAcked();
                const last = try h.lastPublish(if (low == null) 1 else 2);
                const body = low orelse return;
                try testing.expectEqualStrings("stock.low", last.entry.record.publish.routing_key);
                try testing.expectEqualStrings(body, last.entry.record.publish.body);
                try expectTrace(id, last.entry.correlation);
            }
        };
        Case.answer, Case.low = case;
        try run(Case.play);
    }
}

test "what kwspec's harness delivers and replies reaches kw-amqp's consumer as it was, and the app's calls reach the harness as they were" {
    var h: amqp.Client.Test.TestHarness = undefined;
    try h.init(io, a);
    defer h.deinit();
    // In place of the pipe `init` wrote a header into: kwspec's has its own.
    const pipe = try tc.testPipe();
    h.sut_input.close(io);
    h.sut_input = pipe[0];
    defer pipe[1].close(io);
    var broker: records.Broker = undefined;
    try broker.init(io, a, pipe[1], .amqp);
    defer broker.deinit();
    const factory = try h.factory(0);
    defer factory.deinit();
    const member = try factory.make("amqp-0");
    defer member.deinit();
    const c = member.client;

    var arena_state: std.heap.ArenaAllocator = .init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stream: tc.FrameStream = undefined;
    stream.init(io, h.from_sut);
    try stream.header("amqp");
    const Far = struct {
        stream: *tc.FrameStream,
        broker: *records.Broker,
        arena: std.mem.Allocator,

        /// The app's next record of `op`, those until it confirmed too.
        fn next(far: @This(), op: []const u8) !*records.Record {
            while (true) {
                const r = (try records.decode(far.arena, .amqp, "amqp", (try far.stream.next(far.arena)).?)).?;
                try records.confirm(far.broker, r);
                if (std.mem.eql(u8, r.op, op)) return r;
            }
        }
    };
    const far: Far = .{ .stream = &stream, .broker = &broker, .arena = arena };
    const App = struct {
        fn bind(client_: amqp.Client) anyerror![]const u8 {
            return client_.bind(null, "sut.stock", "amq.direct", .{ .consumer_tag = "stock" });
        }
        fn publish(client_: amqp.Client, cause: []const u8) anyerror!void {
            return client_.publish(.{ .body = "{\"item\":\"mug\"}", .options = .{
                .exchange = "amq.direct",
                .routing_key = "stock.ask",
                .publisher_key = "stock-ask",
                .norecord = false,
                .reply_to = "sut.stock",
                .correlation_id = "ask-7",
            } }, .{ .correlation = cause });
        }
    };

    var binding = try io.concurrent(App.bind, .{c});
    const bound = try far.next("bind");
    try testing.expectEqualStrings("stock", try binding.await(io));

    const root = newTrace("deliver");
    const sent = try records.messageOf(arena, .{
        .channel = "amqp",
        .correlation = root,
        .correlation_bytes = &root.toBytes(),
        .exchange = "amq.direct",
        .routing_key = "sut.stock",
        .reply_to = "back",
        .correlation_id = "a-7",
        .body = "{\"item\":\"mug\",\"left\":4}",
    });
    const cause = newTrace("reply").hop(io, 2);
    const cause_bytes = cause.toBytes();
    var publishing = try io.concurrent(App.publish, .{ c, &cause_bytes });
    const published = try far.next("publish");
    try publishing.await(io);
    const reply = try records.replyTo(arena, published, "{\"item\":\"mug\",\"left\":9}");

    for ([_]struct { *records.Record, u64, CorrelationID, ?[]const u8, []const u8, []const u8 }{
        .{ sent, 1, root, "back", "a-7", "{\"item\":\"mug\",\"left\":4}" },
        // In the publish's trace and with its span: no new root.
        .{ reply, 2, cause, null, "ask-7", "{\"item\":\"mug\",\"left\":9}" },
    }) |case| {
        const message, const tag, const id, const reply_to, const correlation_id, const body = case;
        try testing.expectEqual(.yes, records.takes(bound, message));
        try records.deliver(&broker, message, bound, tag);
        var got = (try c.consume(5 * std.time.ns_per_s)) orelse return error.NothingDelivered;
        defer got.deinit();
        const m = got.incoming;
        try testing.expectEqualStrings("stock", m.consumer_tag);
        try testing.expectEqual(tag, m.delivery_tag);
        try testing.expect(!m.redelivered);
        try testing.expectEqualStrings("amq.direct", m.exchange);
        try testing.expectEqualStrings("sut.stock", m.routing_key);
        try testing.expectEqualStrings(body, m.message.body);
        const properties = m.message.basic_properties;
        try testing.expectEqual(reply_to == null, properties.reply_to == null);
        if (reply_to) |to| try testing.expectEqualStrings(to, properties.reply_to.?);
        try testing.expectEqualStrings(correlation_id, properties.correlation_id.?);
        try testing.expectEqualStrings("application/json", properties.content_type.?);
        try testing.expectEqual(0, properties.headers.count());
        try testing.expectEqual(id, m.trace);

        try c.ack(tag, .{});
        const settled = try far.next("ack");
        try testing.expectEqualStrings(try arena.print("{d}", .{tag}), settled.field("delivery-tag").?);
        try testing.expectEqual(id, settled.correlation.?);
    }
}

/// How the stream of control calls of a spawned app ends.
const Ending = enum {
    /// The harness's process is killed while the app runs.
    harness_killed,
    /// It is closed before the app starts: no header, no call.
    closed_at_start,
    /// The app's end of it can't be read: it is a pipe's write end.
    unreadable,
};

/// Spawns the app as a process of its own, ends its control stream by
/// `ending`, and expects it to exit 0 within 5 s with the `.shutdown` record
/// closing its KWEV log. A stream that can't be read is logged once.
fn spawned(ending: Ending) !void {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const exe = try std.Io.Dir.cwd().realPathFileAlloc(io, sut_options.exe, a);
    defer a.free(exe);

    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    // In place of the calls' pipe, which `init` wrote a header into.
    var read_end: ?std.Io.File = null;
    defer if (read_end) |f| f.close(io);
    if (ending != .harness_killed) {
        const pipe = try tc.testPipe();
        h.control.sut_input.close(io);
        if (ending == .closed_at_start) {
            h.control.sut_input = pipe[0];
            pipe[1].close(io);
        } else {
            h.control.sut_input = pipe[1];
            read_end = pipe[0];
        }
    }

    var environ = try testing.environ.createMap(a);
    defer environ.deinit();
    try h.environ(&environ);

    {
        var arena: std.heap.ArenaAllocator = .init(a);
        defer arena.deinit();
        const sample = try std.json.parseFromSlice(sut.Config, a, sut.sample_config, .{});
        defer sample.deinit();
        var config = sample.value;
        config.server.kwev.base_dir = dir;
        config.driver.amqp.config.recording_dir = dir;
        config.driver.public.port = h.port;
        // One consumer: the log is one file, in order.
        config.workers = 1;
        const text = try std.fmt.allocPrint(arena.allocator(), "{f}", .{std.json.fmt(config, .{})});
        try tmp.dir.writeFile(io, .{ .sub_path = "kwspec-sut.json", .data = text });
    }

    // The app's ends are its own: once it has them, this process's are
    // closed, so the pipes end with their holder.
    const theirs = [_]std.Io.File{
        h.control.sut_input,  h.control.sut_output,
        h.upstream.sut_input, h.upstream.sut_output,
        h.broker.sut_input,   h.broker.sut_output,
        h.cron_in[0],         h.cron_out[1],
    };
    const stderr = try tmp.dir.createFile(io, "stderr.log", .{});
    defer stderr.close(io);
    const spawn = std.process.spawn(io, .{
        .argv = &.{exe},
        .cwd = .{ .dir = tmp.dir },
        .environ_map = &environ,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .{ .file = stderr },
        .inherit_files = &theirs,
    });
    for (theirs) |f| f.close(io);
    // In QEMU the app is started by the machine itself, which can't always.
    var child = spawn catch |err| return if (sut_options.foreign and err == error.InvalidExe) error.SkipZigTest else err;
    // The app's consumer waits for its answers as it connects.
    var broker = try io.concurrent(Harness.playBroker, .{&h});
    defer finish(&broker) catch {};

    const Exit = struct {
        term: ?std.process.Child.Term = null,
        done: std.atomic.Value(bool) = .init(false),

        fn wait(self: *@This(), c: *std.process.Child) void {
            self.term = c.wait(io) catch null;
            self.done.store(true, .release);
        }
    };
    var exit: Exit = .{};

    if (ending == .harness_killed) {
        errdefer child.kill(io);
        // It runs: it answers over HTTP.
        try h.order(newTrace("spawned"), "", .bad_request, "{\"error\":\"body\"}");
        // Another process, the only holder of the calls' write end from
        // here on, stands in for the harness.
        var holder = try std.process.spawn(io, .{
            .argv = if (builtin.os.tag == .windows) &.{ "ping", "-n", "60", "127.0.0.1" } else &.{ "sleep", "60" },
            .environ_map = &environ,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
            .inherit_files = &.{h.control.to_sut.?},
        });
        defer holder.kill(io);
        h.control.close();
        try h.order(newTrace("held"), "", .bad_request, "{\"error\":\"body\"}");
        // A killed harness's other streams end with it.
        h.upstream.close();
        try finish(&broker);
        h.broker.close();
        if (builtin.os.tag != .windows) try std.posix.kill(holder.id.?, .KILL);
        // `TerminateProcess` on Windows.
        holder.kill(io);
    }

    var waiting = try io.concurrent(Exit.wait, .{ &exit, &child });
    for (0..500) |_| {
        if (exit.done.load(.acquire)) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    } else {
        // `wait` owns `child`, so it is canceled before the kill.
        waiting.cancel(io);
        child.kill(io);
        return error.AppStillRunning;
    }
    waiting.await(io);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, exit.term.?);
    try testing.expectEqual(@as(u16, @backingInt(core.event.Base.shutdown)), try lastRecorded(tmp.dir));
    if (ending == .unreadable) {
        const log = try tmp.dir.readFileAlloc(io, "stderr.log", a, .limited(1024 * 1024));
        defer a.free(log);
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, log, "control channel: serving stopped"));
    }
}

/// The event id of the last record of the one consumer's KWEV file in `dir`.
fn lastRecorded(dir: std.Io.Dir) !u16 {
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    var last: ?u16 = null;
    var files = dir.iterate();
    while (try files.next(io)) |entry| {
        if (std.mem.indexOf(u8, entry.name, "-thread-") == null) continue;
        const file = try dir.openFile(io, entry.name, .{});
        defer file.close(io);
        var tail: kwev.Tail = .init(a, io, file);
        defer tail.deinit();
        while (try tail.next(arena.allocator(), .final)) |item| switch (item) {
            .record => |r| last = r.event_id,
            else => {},
        };
    }
    return last orelse error.NothingRecorded;
}

test "an app whose harness is killed shuts down" {
    try spawned(.harness_killed);
}

test "an app whose control stream is closed before it starts shuts down" {
    try spawned(.closed_at_start);
}

test "an app whose control stream can't be read shuts down, and logs it once" {
    try spawned(.unreadable);
}
