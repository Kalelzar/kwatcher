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

//! App tests: a whole kwatcher server with a stream mount, over a pipe pair.
//! The test thread plays the peer. In the production build it writes and
//! reads raw bytes; in the test-client build (`-Dtest-client`) it is the
//! harness and speaks KWRC v4 records, so the same tests run in both.

const std = @import("std");
const stream = @import("kw-stream");
const core = @import("kw-core");
const kwatcher = @import("kwatcher");
const kwev = @import("kw-kwev");

const dep = core.deps;
const transport = stream.transport;
const CorrelationID = core.correlation.CorrelationID;
const testing = std.testing;

// ---------------------------------------------------------------------------
// The apps

/// Echoes every line through a `send` route, and stops at the end of the
/// input.
const EchoRoutes = struct {
    pub fn @"recv @echo"(msg: stream.Message, inj: *dep.DepCtx) !void {
        const sch = try inj.require(EchoApp.Scheduler(.lines));
        try sch.send(.{ .reply = .{msg.body} }, .{ .inj = inj });
    }

    pub fn @"send @reply"(ctx: struct { []const u8 }) []const u8 {
        return ctx[0];
    }

    pub fn @"eof @done"(inj: *dep.DepCtx) !void {
        try finish(EchoApp.Scheduler(.lines), inj);
    }
};

/// Closes the mount's output, then shuts the server down.
pub fn finish(comptime S: type, inj: *dep.DepCtx) !void {
    const sch = try inj.require(S);
    try sch.close(.{ .inj = inj });
    const shim = try inj.require(core.scheduler.InternalSchedulerShim);
    try shim.shutdown(.{ .inj = inj });
}

const EchoApp = App(stream.Driver(.{ .framing = .newline })
    .new(.lines)
    .listen(true)
    .jobs(1)
    .routes(stream.From(EchoRoutes))
    .build());

/// LSP framing; answers each message with its length, and each framing
/// fault with its kind, both as raw writes.
const LspRoutes = struct {
    pub fn @"recv @measure"(msg: stream.Message, inj: *dep.DepCtx) !void {
        const sch = try inj.require(LspApp.Scheduler(.lsp));
        var buf: [32]u8 = undefined;
        try sch.write(try std.fmt.bufPrint(&buf, "{d}:{d}", .{ msg.seq, msg.body.len }), .{ .inj = inj });
    }

    pub fn @"fault @report"(fault: stream.Fault, inj: *dep.DepCtx) !void {
        const sch = try inj.require(LspApp.Scheduler(.lsp));
        var buf: [64]u8 = undefined;
        try sch.write(try std.fmt.bufPrint(&buf, "fault:{t}@{d}", .{ fault.kind, fault.offset }), .{ .inj = inj });
    }

    pub fn @"eof @done"(inj: *dep.DepCtx) !void {
        try finish(LspApp.Scheduler(.lsp), inj);
    }
};

const LspApp = App(stream.Driver(.{ .framing = .content_length, .max_message_len = 16 })
    .new(.lsp)
    .listen(true)
    .jobs(1)
    .routes(stream.From(LspRoutes))
    .build());

/// One stream mount in a server, with what its routes need.
pub fn App(comptime mount: anytype) type {
    return AppWith(mount, &.{});
}

/// `App` with lifecycle routes.
pub fn AppWith(comptime mount: anytype, comptime lifecycle: []const type) type {
    return struct {
        pub const drivers = core.DriverRegistry.new()
            .client(.{ .name = "stream-test" })
            .lifecycle(lifecycle)
            .registerHandler(mount);
        pub const Scheduler = drivers.SchedulerMap();
        const key = drivers.drivers[1].key;

        /// What every scope sees: the allocator owner, the server config
        /// (KWEV goes to a temporary directory), a fixed user, so no new
        /// trace root has to look up the host's, and a JSON-RPC peer for the
        /// apps that speak it.
        const Statics = struct {
            persistent: *core.mem.PersistentAllocator,
            config: kwatcher.server.Config,
            user: core.schema.UserInfo,
            rpc: *stream.jsonrpc.Peer,
        };

        /// What stamping needs per event.
        const Scoped = struct {
            properties: core.event.Properties = .{},
        };

        /// Runs the app on `ends` until it shuts itself down, with the peer
        /// played by `peer` on the test thread. KWEV files go to `kwev_dir`.
        pub fn run(ends: stream.Endpoints, kwev_dir: []const u8, peer: anytype) !void {
            return runWith(ends, kwev_dir, peer, 1);
        }

        /// `run` with `consumers` consumer tasks.
        pub fn runWith(ends: stream.Endpoints, kwev_dir: []const u8, peer: anytype, consumers: u8) !void {
            const io = testing.io;
            const a = testing.allocator;
            var persistent = core.mem.PersistentAllocator.init(io, a);
            defer persistent.deinit();
            var rpc: stream.jsonrpc.Peer = .init(io, a);
            defer rpc.deinit();
            const root = try persistent.suballocator("test");
            const di = try root.suballocator("di");
            var statics: Statics = .{
                .persistent = &persistent,
                .config = .{ .kwev = .{ .base_dir = kwev_dir } },
                .user = .{ .hostname = "host", .username = "user", .id = "user@host", .allocator = a },
                .rpc = &rpc,
            };
            var endpoints: stream.EndpointsCtx = .{ .endpoints = ends };
            var environ = std.process.Environ.Map.init(a);
            defer environ.deinit();
            var deps = dep.DependencyContainer(struct {}).new(io, drivers, di)
                .static(.all, &statics)
                .scoped(.all, Scoped)
                .static(key, &endpoints);
            var server = kwatcher.server.Server(@TypeOf(deps), drivers).init(io, &environ, root, deps, consumers) catch |err| {
                deps.deinit(di);
                return err;
            };
            defer server.deinit();
            const S = @TypeOf(server);
            const Runner = struct {
                fn start(s: *S) anyerror!void {
                    try s.start();
                }
            };
            var task = try io.concurrent(Runner.start, .{&server});
            // The peer always ends the app's input, which stops the app, so
            // the server is awaited even when the peer failed.
            const played = peer.play();
            const served = task.await(io);
            try played;
            try served;
        }
    };
}

// ---------------------------------------------------------------------------
// The peer

/// The other ends of the app's fds. Sends bytes to the app and collects what
/// it writes back: raw bytes in the production build; `read`/`close`
/// records out and `write`/`close` records back in the test-client build.
pub const Peer = struct {
    to_app: std.Io.File,
    from_app: std.Io.File,
    /// What to send: each chunk with the correlation id the harness gives it.
    chunks: []const Chunk = &.{},
    /// Test client: the id of the harness's `close` record. By default the
    /// last chunk's, or a new root when there are none.
    close_correlation: ?CorrelationID = null,
    /// Bytes to send as they are, whatever the build (instead of `chunks`).
    raw_input: ?[]const u8 = null,
    /// What came back: the bytes (test client: the `write` records' data).
    received: std.ArrayList(u8) = .empty,
    /// Test client: the records that came back; their data points into `raw`.
    records: std.ArrayList(Record) = .empty,
    raw: std.ArrayList(u8) = .empty,

    const Chunk = struct { bytes: []const u8, correlation: CorrelationID = .unset };
    const Record = struct { op: transport.Ops, correlation: CorrelationID, data: []const u8 };

    pub fn deinit(self: *Peer) void {
        self.received.deinit(testing.allocator);
        self.records.deinit(testing.allocator);
        self.raw.deinit(testing.allocator);
    }

    pub fn play(self: *Peer) !void {
        // Even when sending fails, the app's input is closed (and it stops).
        const sent = self.send();
        const got = try transport.testReadAll(self.from_app);
        try sent;
        if (transport.test_client) {
            self.raw = .fromOwnedSlice(got);
            try self.parseRecords();
        } else {
            self.received = .fromOwnedSlice(got);
        }
    }

    fn send(self: *Peer) !void {
        const io = testing.io;
        defer self.to_app.close(io);
        if (self.raw_input) |bytes| return self.to_app.writeStreamingAll(io, bytes);
        if (!transport.test_client) {
            for (self.chunks) |c| try self.to_app.writeStreamingAll(io, c.bytes);
            return;
        }
        var buffer: [256]u8 = undefined;
        var fw = self.to_app.writerStreaming(io, &buffer);
        var rec = try core.recorder.Recorder(transport.Ops).init(io, testing.allocator, &fw.interface, transport.driver_name);
        defer rec.deinit();
        for (self.chunks) |c| {
            const id = c.correlation.toBytes();
            try rec.begin(.read, &id);
            try rec.str(c.bytes);
            try rec.end();
        }
        // With nothing sent, the harness's close roots its own trace.
        const id = if (self.close_correlation) |c| c.toBytes() else if (self.chunks.len > 0) self.chunks[self.chunks.len - 1].correlation.toBytes() else CorrelationID.newSyntheticRoot(io, 0, CorrelationID.hash("harness:close")).toBytes();
        try rec.begin(.close, &id);
        try rec.end();
        try fw.interface.flush();
    }

    /// Splits what came back into records, and collects the `write` data
    /// in `received`, so the tests check the bytes either way.
    fn parseRecords(self: *Peer) !void {
        var r: core.reader.Reader(transport.Ops) = .{ .buffer = self.raw.items, .allocator = testing.allocator };
        const header = try r.header();
        try testing.expectEqual(@as(u8, 4), header.version);
        try testing.expectEqualStrings(transport.driver_name, header.driver);
        while (try r.next()) |record| {
            const bytes: []const u8 = switch (record.op) {
                .write => try r.str(),
                else => "",
            };
            try self.received.appendSlice(testing.allocator, bytes);
            try self.records.append(testing.allocator, .{
                .op = record.op,
                .correlation = transport.correlationOf(record.correlation),
                .data = bytes,
            });
        }
    }
};

/// A pipe pair for an app: what the app reads and writes, and the peer's
/// ends.
pub const Wiring = struct {
    app: stream.Endpoints,
    to_app: std.Io.File,
    from_app: std.Io.File,

    pub fn init() !Wiring {
        const input = try transport.testPipe();
        const output = try transport.testPipe();
        return .{
            .app = .{ .input = input[0], .output = output[1] },
            .to_app = input[1],
            .from_app = output[0],
        };
    }

    /// The app closes its output itself; the peer closes what it writes.
    pub fn deinit(self: Wiring) void {
        self.app.input.close(testing.io);
        self.from_app.close(testing.io);
    }
};

// ---------------------------------------------------------------------------
// KWEV

/// The records of every per-thread KWEV file in `dir`.
pub fn recordedEvents(arena: std.mem.Allocator, dir: std.Io.Dir) ![]const kwev.structures.Event.EventData {
    const io = testing.io;
    var out: std.ArrayList(kwev.structures.Event.EventData) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.find(u8, entry.name, "-thread-") == null) continue;
        const file = try dir.openFile(io, entry.name, .{});
        defer file.close(io);
        var fr = file.reader(io, &.{});
        const bytes = try fr.interface.allocRemaining(arena, .unlimited);
        var fixed = std.Io.Reader.fixed(bytes);
        var reader: kwev.Reader = .{ .reader = &fixed };
        for (try reader.readAll(arena)) |chunk| switch (chunk) {
            .streamed_event => |se| try out.appendSlice(arena, se.records),
            else => {},
        };
    }
    return out.items;
}

/// The correlation id in a KWEV record's properties.
pub fn recordedId(record: kwev.structures.Event.EventData) !CorrelationID {
    const marker = ".correlation_id=\"";
    const at = std.mem.find(u8, record.properties, marker) orelse return error.NoCorrelation;
    const start = at + marker.len;
    const end = std.mem.findScalarPos(u8, record.properties, start, '"') orelse return error.NoCorrelation;
    return CorrelationID.parse(record.properties[start..end]) orelse error.NoCorrelation;
}

pub fn eventId(comptime A: type, comptime name: []const u8) u16 {
    const ET = A.drivers.EventList();
    return @backingInt(@field(ET, name));
}

// ---------------------------------------------------------------------------
// Tests

test "an app echoes lines over a pipe pair; every message is a KWEV event on one trace per line" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const kwev_dir = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(kwev_dir);

    const harness = [_]CorrelationID{
        CorrelationID.newSyntheticRoot(io, 0, CorrelationID.hash("harness:1")),
        CorrelationID.newSyntheticRoot(io, 0, CorrelationID.hash("harness:2")),
        CorrelationID.newSyntheticRoot(io, 0, CorrelationID.hash("harness:3")),
    };
    const harness_close = CorrelationID.newSyntheticRoot(io, 0, CorrelationID.hash("harness:close"));
    const wiring = try Wiring.init();
    defer wiring.deinit();
    // Lines split across reads and two in one read.
    var peer: Peer = .{
        .to_app = wiring.to_app,
        .from_app = wiring.from_app,
        .chunks = &.{
            .{ .bytes = "hel", .correlation = harness[0] },
            .{ .bytes = "lo\nwor", .correlation = harness[1] },
            .{ .bytes = "ld\nthird\n", .correlation = harness[2] },
        },
        .close_correlation = harness_close,
    };
    defer peer.deinit();
    try EchoApp.run(wiring.app, kwev_dir, &peer);

    try testing.expectEqualStrings("hello\nworld\nthird\n", peer.received.items);

    if (transport.test_client) {
        // The harness's ids come back on what they caused: a line's id is
        // that of the record that completed it, and the app's close (from
        // its eof route) is on the trace of the harness's close.
        const records = peer.records.items;
        try testing.expectEqual(@as(usize, 4), records.len);
        const expected = [_]struct { transport.Ops, []const u8, CorrelationID }{
            .{ .write, "hello\n", harness[1] },
            .{ .write, "world\n", harness[2] },
            .{ .write, "third\n", harness[2] },
            .{ .close, "", harness_close },
        };
        for (expected, records) |e, got| {
            try testing.expectEqual(e[0], got.op);
            try testing.expectEqualStrings(e[1], got.data);
            try testing.expect(got.correlation.sameTrace(e[2]));
            try testing.expect(got.correlation.isSynthetic());
            try testing.expect(!std.meta.eql(got.correlation, e[2]));
        }
        try testing.expect(!records[3].correlation.sameTrace(harness[2]));
    }

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const events = try recordedEvents(arena_state.allocator(), tmp.dir);
    const recv = eventId(EchoApp, "lines_recv");
    const send = eventId(EchoApp, "lines_send");
    const close = eventId(EchoApp, "lines_close");
    const eof = eventId(EchoApp, "lines_eof");
    var recvs: std.ArrayList(CorrelationID) = .empty;
    defer recvs.deinit(testing.allocator);
    var sends: std.ArrayList(CorrelationID) = .empty;
    defer sends.deinit(testing.allocator);
    var counts = [_]usize{ 0, 0 };
    var eof_id: CorrelationID = .unset;
    for (events) |record| {
        if (record.event_id == recv) {
            try recvs.append(testing.allocator, try recordedId(record));
            try testing.expect(std.mem.startsWith(u8, record.data, ".{.seq="));
        } else if (record.event_id == send) {
            try sends.append(testing.allocator, try recordedId(record));
            try testing.expectEqualStrings(".{.route=\"reply\"}", record.data);
        } else if (record.event_id == close) {
            counts[0] += 1;
        } else if (record.event_id == eof) {
            counts[1] += 1;
            eof_id = try recordedId(record);
        }
    }
    try testing.expectEqual(@as(usize, 3), recvs.items.len);
    try testing.expectEqual(@as(usize, 3), sends.items.len);
    try testing.expectEqual([_]usize{ 1, 1 }, counts);
    // The end of the input is no line's: on the harness's close's trace in
    // the test client, its own otherwise.
    if (transport.test_client) try testing.expect(eof_id.sameTrace(harness_close));
    for (recvs.items) |r| try testing.expect(!eof_id.sameTrace(r));
    // Each reply continues the trace of the line it answers, and no two
    // lines share one.
    for (recvs.items) |r| {
        var continued: usize = 0;
        for (sends.items) |s| {
            if (s.sameTrace(r)) continued += 1;
        }
        if (!transport.test_client) try testing.expectEqual(@as(usize, 1), continued);
        try testing.expect(continued >= 1);
    }
    if (!transport.test_client) {
        for (recvs.items, 0..) |a, i| for (recvs.items[i + 1 ..]) |b| try testing.expect(!a.sameTrace(b));
    }
}

test "Content-Length framing: split and coalesced messages, and a bad header is a fault event the app survives" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const kwev_dir = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(kwev_dir);
    const wiring = try Wiring.init();
    defer wiring.deinit();
    const id = CorrelationID.newSyntheticRoot(io, 0, CorrelationID.hash("harness"));
    var peer: Peer = .{
        .to_app = wiring.to_app,
        .from_app = wiring.from_app,
        .chunks = &.{
            // Split: the header and the body over three reads.
            .{ .bytes = "Content-Len", .correlation = id },
            .{ .bytes = "gth: 5\r\n\r\nhel", .correlation = id },
            // Coalesced: the rest of one message, a whole one, a bad
            // header with its body, an oversized message and a good one.
            .{ .bytes = "loContent-Length: 0\r\n\r\nContent-Length: x\r\n\r\n{}" ++
                "Content-Length: 17\r\n\r\n12345678901234567" ++
                "Content-Length: 2\r\n\r\n{}", .correlation = id },
            // The input ends inside a message.
            .{ .bytes = "Content-Length: 9\r\n\r\n{", .correlation = id },
        },
    };
    defer peer.deinit();
    try LspApp.run(wiring.app, kwev_dir, &peer);

    const expected = [_][]const u8{ "0:5", "1:0", "fault:bad_content_length@47", "fault:message_too_large@70", "2:2", "fault:truncated@153" };
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    for (expected) |e| try stream.framing.encode(.content_length, e, &aw.writer);
    try testing.expectEqualStrings(aw.written(), peer.received.items);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const events = try recordedEvents(arena_state.allocator(), tmp.dir);
    var faults: usize = 0;
    for (events) |record| {
        if (record.event_id == eventId(LspApp, "lsp_fault")) faults += 1;
    }
    try testing.expectEqual(@as(usize, 3), faults);
}

test "test client: a stream that is not KWRC is a transport fault, then the input ends" {
    if (!transport.test_client) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const kwev_dir = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(kwev_dir);
    const wiring = try Wiring.init();
    defer wiring.deinit();
    var peer: Peer = .{
        .to_app = wiring.to_app,
        .from_app = wiring.from_app,
        .raw_input = "Content-Length: 2\r\n\r\n{}",
    };
    defer peer.deinit();
    try LspApp.run(wiring.app, kwev_dir, &peer);

    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try stream.framing.encode(.content_length, "fault:transport@0", &aw.writer);
    try testing.expectEqualStrings(aw.written(), peer.received.items);
    try testing.expectEqual(transport.Ops.close, peer.records.items[peer.records.items.len - 1].op);
}

/// Stops the server on its first message.
const QuitRoutes = struct {
    pub fn @"recv @quit"(msg: stream.Message, inj: *dep.DepCtx) !void {
        _ = msg;
        const shim = try inj.require(core.scheduler.InternalSchedulerShim);
        try shim.shutdown(.{ .inj = inj });
    }
};

const QuitApp = App(stream.Driver(.{ .framing = .raw })
    .new(.quit)
    .listen(true)
    .jobs(1)
    .routes(stream.From(QuitRoutes))
    .build());

test "stopping the server cancels a read blocked on an input that stays open" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const kwev_dir = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(kwev_dir);
    const wiring = try Wiring.init();
    defer wiring.deinit();
    // The app never writes: its output is closed here, not by the app.
    defer wiring.app.output.close(io);
    // Sends one message and leaves the input open: the reader goes back to
    // a read that only cancelation ends.
    const Opener = struct {
        to_app: std.Io.File,
        fn play(self: *@This()) !void {
            if (transport.test_client) {
                var buffer: [256]u8 = undefined;
                var fw = self.to_app.writerStreaming(testing.io, &buffer);
                var rec = try core.recorder.Recorder(transport.Ops).init(testing.io, testing.allocator, &fw.interface, transport.driver_name);
                defer rec.deinit();
                const id = CorrelationID.newSyntheticRoot(testing.io, 0, CorrelationID.hash("harness")).toBytes();
                try rec.begin(.read, &id);
                try rec.str("quit");
                try rec.end();
                try fw.interface.flush();
            } else {
                try self.to_app.writeStreamingAll(testing.io, "quit");
            }
        }
    };
    var opener: Opener = .{ .to_app = wiring.to_app };
    try QuitApp.run(wiring.app, kwev_dir, &opener);
    wiring.to_app.close(io);
}

/// At start: one message through a `send` route, one `send` that writes
/// nothing, then close the output and stop.
const Hello = struct {
    pub fn @"START @hello"(inj: *dep.DepCtx) !void {
        const sch = try inj.require(OutApp.Scheduler(.out));
        try sch.send(.{ .greet = .{"hello"} }, .{ .inj = inj });
        try sch.send(.{ .nothing = .{} }, .{ .inj = inj });
        try finish(OutApp.Scheduler(.out), inj);
    }
};

const OutRoutes = struct {
    pub fn @"send @greet"(ctx: struct { []const u8 }) ?[]const u8 {
        return ctx[0];
    }

    /// Declines: a null result writes nothing.
    pub fn @"send @nothing"() ?[]const u8 {
        return null;
    }
};

const OutApp = AppWith(stream.Driver(.{ .framing = .newline })
    .new(.out)
    .listen(false)
    .jobs(0)
    .routes(stream.From(OutRoutes))
    .build(), core.lifecycle.From(Hello));

test "a mount that only writes: send routes, a declined send, close" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const kwev_dir = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(kwev_dir);
    const wiring = try Wiring.init();
    defer wiring.deinit();
    var peer: Peer = .{ .to_app = wiring.to_app, .from_app = wiring.from_app };
    defer peer.deinit();
    try OutApp.run(wiring.app, kwev_dir, &peer);
    try testing.expectEqualStrings("hello\n", peer.received.items);
    if (transport.test_client) {
        try testing.expectEqual(@as(usize, 2), peer.records.items.len);
        try testing.expectEqual(transport.Ops.close, peer.records.items[1].op);
    }
}

test {
    // JSON-RPC over this driver; it shares this file's app and peer helpers.
    _ = @import("jsonrpc_app_test.zig");
}
