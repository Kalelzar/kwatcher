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

//! App tests: JSON-RPC middleware on a stream mount's `recv` route, in a
//! whole kwatcher server over a pipe pair, in both transports (see
//! `app_test.zig`, whose helpers these use). `jsonrpc.zig`'s own tests drive
//! the same middleware from an in-memory message source.

const std = @import("std");
const stream = @import("kw-stream");
const core = @import("kw-core");
const app_test = @import("app_test.zig");

const jsonrpc = stream.jsonrpc;
const dep = core.deps;
const transport = stream.transport;
const CorrelationID = core.correlation.CorrelationID;
const testing = std.testing;

/// `body` with its Content-Length header.
inline fn frame(comptime body: []const u8) []const u8 {
    return std.fmt.comptimePrint("Content-Length: {d}\r\n\r\n{s}", .{ body.len, body });
}

// ---------------------------------------------------------------------------
// Requests, notifications and errors

const CalcMethods = struct {
    pub fn subtract(params: jsonrpc.Params([2]i64)) i64 {
        return params.value[0] - params.value[1];
    }

    /// A notification, answered with one of ours.
    pub fn note(params: jsonrpc.Params(struct { text: []const u8 }), call: jsonrpc.Call) !void {
        try call.notify("echo", .{ .text = params.value.text });
    }
};

const CalcRoutes = struct {
    pub fn @"recv @rpc"(msg: stream.Message, inj: *dep.DepCtx, peer: *jsonrpc.Peer) !void {
        const out = stream.rpcSink(try inj.require(CalcApp.Scheduler(.rpc)), inj);
        try peer.receive(CalcMethods, msg.body, out.sink(), inj);
    }

    pub fn @"eof @done"(inj: *dep.DepCtx, peer: *jsonrpc.Peer) !void {
        peer.close();
        try app_test.finish(CalcApp.Scheduler(.rpc), inj);
    }
};

const CalcApp = app_test.App(stream.Driver(.{ .framing = .content_length })
    .new(.rpc)
    .listen(true)
    .jobs(1)
    .routes(stream.From(CalcRoutes))
    .build());

test "JSON-RPC on a stream mount: responses with the request's id, notifications, errors, a batch" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const kwev_dir = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(kwev_dir);
    const wiring = try app_test.Wiring.init();
    defer wiring.deinit();
    var ids: [6]CorrelationID = undefined;
    for (&ids, 0..) |*id, i| id.* = CorrelationID.newSyntheticRoot(io, @intCast(i), CorrelationID.hash("harness"));
    var peer: app_test.Peer = .{
        .to_app = wiring.to_app,
        .from_app = wiring.from_app,
        .chunks = &.{
            .{ .bytes = frame(
                \\{"jsonrpc":"2.0","method":"subtract","params":[42,23],"id":1}
            ), .correlation = ids[0] },
            .{ .bytes = frame(
                \\{"jsonrpc":"2.0","method":"note","params":{"text":"hi"}}
            ), .correlation = ids[1] },
            .{ .bytes = frame(
                \\{"jsonrpc":"2.0","method":"nope","id":"a"}
            ), .correlation = ids[2] },
            .{ .bytes = frame(
                \\{"jsonrpc": "2.0", "method": "foobar, "params": "bar", "baz]
            ), .correlation = ids[3] },
            .{ .bytes = frame(
                \\{"jsonrpc":"2.0","method":1}
            ), .correlation = ids[4] },
            .{ .bytes = frame(
                \\[{"jsonrpc":"2.0","method":"subtract","params":[1,2],"id":2},{"jsonrpc":"2.0","method":"note","params":{"text":"b"}},5]
            ), .correlation = ids[5] },
        },
    };
    defer peer.deinit();
    try CalcApp.run(wiring.app, kwev_dir, &peer);

    // One consumer: what goes out is in the order it was written.
    const expected = frame(
        \\{"jsonrpc":"2.0","id":1,"result":19}
    ) ++ frame(
        \\{"jsonrpc":"2.0","method":"echo","params":{"text":"hi"}}
    ) ++ frame(
        \\{"jsonrpc":"2.0","id":"a","error":{"code":-32601,"message":"Method not found"}}
    ) ++ frame(
        \\{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"Parse error"}}
    ) ++ frame(
        \\{"jsonrpc":"2.0","id":null,"error":{"code":-32600,"message":"Invalid Request"}}
    ) ++ frame(
        \\{"jsonrpc":"2.0","method":"echo","params":{"text":"b"}}
    ) ++ frame(
        \\[{"jsonrpc":"2.0","id":2,"result":-1},{"jsonrpc":"2.0","id":null,"error":{"code":-32600,"message":"Invalid Request"}}]
    );
    try testing.expectEqualStrings(expected, peer.received.items);

    // Every message out is a `write` event on the trace of the message
    // that caused it.
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const events = try app_test.recordedEvents(arena_state.allocator(), tmp.dir);
    var recvs: std.ArrayList(CorrelationID) = .empty;
    defer recvs.deinit(testing.allocator);
    var writes: std.ArrayList(CorrelationID) = .empty;
    defer writes.deinit(testing.allocator);
    for (events) |record| {
        if (record.event_id == app_test.eventId(CalcApp, "rpc_recv")) try recvs.append(testing.allocator, try app_test.recordedId(record));
        if (record.event_id == app_test.eventId(CalcApp, "rpc_write")) try writes.append(testing.allocator, try app_test.recordedId(record));
    }
    try testing.expectEqual(@as(usize, 6), recvs.items.len);
    try testing.expectEqual(@as(usize, 7), writes.items.len);
    for (writes.items) |w| {
        var caused_by: usize = 0;
        for (recvs.items) |r| {
            if (w.sameTrace(r)) caused_by += 1;
        }
        try testing.expectEqual(@as(usize, 1), caused_by);
    }
}

// ---------------------------------------------------------------------------
// An LSP-shaped server: initialize, didOpen -> a request to the client ->
// publishDiagnostics. Not an LSP implementation: just its shape.

const Position = struct { line: u32, character: u32 };
const Range = struct { start: Position, end: Position };
const Diagnostic = struct { range: Range, severity: u8, message: []const u8 };
const TextDocumentItem = struct { uri: []const u8, languageId: []const u8, version: i64, text: []const u8 };
const ConfigurationItem = struct { section: []const u8 };
const Settings = struct { severity: u8 };

const LspMethods = struct {
    pub fn initialize(params: jsonrpc.Params(struct { processId: ?i64 = null, rootUri: ?[]const u8 = null })) struct {
        capabilities: struct { textDocumentSync: u8 },
        serverInfo: struct { name: []const u8 },
    } {
        _ = params;
        return .{ .capabilities = .{ .textDocumentSync = 1 }, .serverInfo = .{ .name = "kw-lsp-example" } };
    }

    pub fn initialized() void {}

    /// Asks the client for its settings (a request to the peer, awaited),
    /// then publishes a diagnostic per line holding "TODO".
    pub fn @"textDocument/didOpen"(params: jsonrpc.Params(struct { textDocument: TextDocumentItem }), call: jsonrpc.Call) !void {
        const doc = params.value.textDocument;
        const items = [_]ConfigurationItem{.{ .section = "example" }};
        const config = try call.request([]const Settings, "workspace/configuration", .{ .items = &items }, .{ .timeout = .fromSeconds(10) });
        defer config.deinit();
        const settings = switch (config.value) {
            .result => |r| if (r.len == 1) r[0] else return error.NoSettings,
            .@"error" => return error.NoSettings,
        };
        var found: [8]Diagnostic = undefined;
        var n: usize = 0;
        var lines = std.mem.splitScalar(u8, doc.text, '\n');
        var line: u32 = 0;
        while (lines.next()) |text| : (line += 1) {
            const at = std.mem.find(u8, text, "TODO") orelse continue;
            if (n == found.len) break;
            found[n] = .{
                .range = .{ .start = .{ .line = line, .character = @intCast(at) }, .end = .{ .line = line, .character = @intCast(at + 4) } },
                .severity = settings.severity,
                .message = "TODO left",
            };
            n += 1;
        }
        try call.notify("textDocument/publishDiagnostics", .{ .uri = doc.uri, .diagnostics = found[0..n] });
    }

    pub fn shutdown() void {}
};

const LspRoutes = struct {
    pub fn @"recv @rpc"(msg: stream.Message, inj: *dep.DepCtx, peer: *jsonrpc.Peer) !void {
        const out = stream.rpcSink(try inj.require(LspApp.Scheduler(.lsp)), inj);
        try peer.receive(LspMethods, msg.body, out.sink(), inj);
    }

    pub fn @"eof @done"(inj: *dep.DepCtx, peer: *jsonrpc.Peer) !void {
        peer.close();
        try app_test.finish(LspApp.Scheduler(.lsp), inj);
    }
};

const LspApp = app_test.App(stream.Driver(.{ .framing = .content_length })
    .new(.lsp)
    .listen(true)
    .jobs(1)
    .routes(stream.From(LspRoutes))
    .build());

/// The client side of a conversation, on the test thread: sends a message,
/// waits for what comes back, answers. Framed bytes in the production
/// build; KWRC `read` records out and `write` records back in the test
/// client's.
const Client = struct {
    to_app: std.Io.File,
    from_app: std.Io.File,
    /// The conversation.
    script: *const fn (*Client) anyerror!void,
    out_buffer: [4096]u8 = undefined,
    out: std.Io.File.Writer = undefined,
    recorder: ?core.recorder.Recorder(transport.Ops) = null,
    sent: u32 = 0,
    /// What came from the app so far.
    raw: std.ArrayList(u8) = .empty,
    /// Production: the bytes of `raw` fed to `decoder`.
    decoder: ?stream.framing.Decoder = null,
    fed: usize = 0,
    /// Test client: the `write` records taken from `raw`.
    taken: usize = 0,
    ended: bool = false,

    const Message = struct {
        body: []u8,
        /// Test client: the id of the `write` record (unset otherwise).
        correlation: CorrelationID,
    };

    fn deinit(self: *Client) void {
        if (self.recorder) |*r| r.deinit();
        if (self.decoder) |*d| d.deinit();
        self.raw.deinit(testing.allocator);
    }

    pub fn play(self: *Client) !void {
        self.out = self.to_app.writerStreaming(testing.io, &self.out_buffer);
        self.decoder = .init(testing.allocator, .content_length, 1 << 20);
        const talked = self.script(self);
        // The app's input ends whatever happened, which stops the app.
        const ended = self.end();
        var unread: usize = 0;
        while (self.next() catch null) |m| {
            testing.allocator.free(m.body);
            unread += 1;
        }
        try talked;
        try ended;
        try testing.expectEqual(@as(usize, 0), unread);
    }

    /// Sends `body` as one message; its harness id in the test client.
    fn send(self: *Client, body: []const u8) !CorrelationID {
        const io = testing.io;
        var framed: std.Io.Writer.Allocating = .init(testing.allocator);
        defer framed.deinit();
        try stream.framing.encode(.content_length, body, &framed.writer);
        const w = &self.out.interface;
        self.sent += 1;
        var id: CorrelationID = .unset;
        if (transport.test_client) {
            if (self.recorder == null) self.recorder = try .init(io, testing.allocator, w, transport.driver_name);
            const rec = &self.recorder.?;
            id = CorrelationID.newSyntheticRoot(io, self.sent, CorrelationID.hash("client"));
            const bytes = id.toBytes();
            try rec.begin(.read, &bytes);
            try rec.str(framed.written());
            try rec.end();
        } else {
            try w.writeAll(framed.written());
        }
        try w.flush();
        return id;
    }

    fn end(self: *Client) !void {
        defer self.to_app.close(testing.io);
        if (self.recorder) |*rec| {
            const bytes = CorrelationID.newSyntheticRoot(testing.io, 0, CorrelationID.hash("client:close")).toBytes();
            try rec.begin(.close, &bytes);
            try rec.end();
            try self.out.interface.flush();
        }
    }

    /// The next message `expected` must be; its correlation id.
    fn expect(self: *Client, expected: []const u8) !CorrelationID {
        const m = (try self.next()) orelse return error.AppEnded;
        defer testing.allocator.free(m.body);
        try testing.expectEqualStrings(expected, m.body);
        return m.correlation;
    }

    /// The next message from the app, or null once its output ended.
    fn next(self: *Client) !?Message {
        while (true) {
            if (try self.take()) |m| return m;
            if (self.ended) return null;
            try self.raw.ensureUnusedCapacity(testing.allocator, 4096);
            const n = self.from_app.readStreaming(testing.io, &.{self.raw.unusedCapacitySlice()}) catch |e| switch (e) {
                error.EndOfStream => {
                    self.ended = true;
                    continue;
                },
                else => return e,
            };
            self.raw.items.len += n;
        }
    }

    /// The next whole message in what came so far.
    fn take(self: *Client) !?Message {
        if (!transport.test_client) {
            const d = &self.decoder.?;
            if (self.fed < self.raw.items.len) {
                try d.feed(self.raw.items[self.fed..]);
                self.fed = self.raw.items.len;
            }
            return switch (d.next() orelse return null) {
                .message => |body| .{ .body = try testing.allocator.dupe(u8, body), .correlation = .unset },
                .fault => error.BadFraming,
            };
        }
        // Each `write` record holds one framed message.
        var r: core.reader.Reader(transport.Ops) = .{ .buffer = self.raw.items, .allocator = testing.allocator };
        _ = r.header() catch |e| switch (e) {
            error.TruncatedRecording => return null,
            else => return e,
        };
        var index: usize = 0;
        while (true) {
            const record = (r.next() catch |e| switch (e) {
                error.TruncatedRecording => return null,
                else => return e,
            }) orelse return null;
            if (record.op != .write) continue;
            const data = try r.str();
            if (index < self.taken) {
                index += 1;
                continue;
            }
            self.taken += 1;
            return .{ .body = try unframe(data), .correlation = transport.correlationOf(record.correlation) };
        }
    }
};

/// The body of one Content-Length frame.
fn unframe(data: []const u8) ![]u8 {
    var d = stream.framing.Decoder.init(testing.allocator, .content_length, 1 << 20);
    defer d.deinit();
    try d.feed(data);
    const item = d.next() orelse return error.BadFraming;
    if (item != .message or d.next() != null) return error.BadFraming;
    return testing.allocator.dupe(u8, item.message);
}

fn lspConversation(c: *Client) !void {
    const init_id = try c.send(
        \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"processId":null,"rootUri":"file:///","capabilities":{}}}
    );
    const init_reply = try c.expect(
        \\{"jsonrpc":"2.0","id":1,"result":{"capabilities":{"textDocumentSync":1},"serverInfo":{"name":"kw-lsp-example"}}}
    );
    _ = try c.send(
        \\{"jsonrpc":"2.0","method":"initialized","params":{}}
    );
    const open_id = try c.send(
        \\{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"file:///a.txt","languageId":"plaintext","version":1,"text":"a\nTODO: b\nc TODO\n"}}}
    );
    // The server asks before it answers; its own ids count from 1.
    const asked = try c.expect(
        \\{"jsonrpc":"2.0","id":1,"method":"workspace/configuration","params":{"items":[{"section":"example"}]}}
    );
    _ = try c.send(
        \\{"jsonrpc":"2.0","id":1,"result":[{"severity":2}]}
    );
    const published = try c.expect(
        \\{"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"file:///a.txt","diagnostics":[{"range":{"start":{"line":1,"character":0},"end":{"line":1,"character":4}},"severity":2,"message":"TODO left"},{"range":{"start":{"line":2,"character":2},"end":{"line":2,"character":6}},"severity":2,"message":"TODO left"}]}}
    );
    _ = try c.send(
        \\{"jsonrpc":"2.0","id":2,"method":"shutdown"}
    );
    _ = try c.expect(
        \\{"jsonrpc":"2.0","id":2,"result":null}
    );
    if (transport.test_client) {
        // What the server wrote continues the trace of what caused it,
        // also across its wait for the client's answer.
        try testing.expect(init_reply.sameTrace(init_id));
        try testing.expect(asked.sameTrace(open_id));
        try testing.expect(published.sameTrace(open_id));
    }
}

test "LSP-shaped: initialize, then didOpen asks the client for its settings and publishes diagnostics" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const kwev_dir = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(kwev_dir);
    const wiring = try app_test.Wiring.init();
    defer wiring.deinit();
    var client: Client = .{ .to_app = wiring.to_app, .from_app = wiring.from_app, .script = lspConversation };
    defer client.deinit();
    // didOpen waits for the client's answer on one consumer; the answer is
    // read, and the request written, on the other.
    try LspApp.runWith(wiring.app, kwev_dir, &client, 2);
}
