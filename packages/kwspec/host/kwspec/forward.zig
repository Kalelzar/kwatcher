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

//! A request of the SUT's sent on to a real upstream (KWSPEC design §10.1), and
//! the response as it came. Only the origin is another: the scheme, the host
//! and the port, and so the `Host` header. What is of one connection alone (RFC
//! 9110, §7.6.1) is not passed on, in either direction, and the length of the
//! request's body is counted anew. Nothing else is added or taken away: no
//! `User-Agent`, no `Accept-Encoding`, no redirect followed, no body
//! decompressed.

const std = @import("std");
const records = @import("records.zig");

const Pair = records.Pair;
const Record = records.Record;

/// The most an upstream's status line and headers may take.
const head_limit = 64 << 10;

const of_connection = [_][]const u8{ "connection", "proxy-connection", "keep-alive", "te", "trailer", "transfer-encoding", "upgrade" };

/// Whether the header `name`, one of `headers`, is of one connection alone.
fn ofConnection(name: []const u8, headers: []const Pair) bool {
    for (of_connection) |other| if (std.ascii.eqlIgnoreCase(name, other)) return true;
    for (headers) |h| {
        if (!std.ascii.eqlIgnoreCase(h.name, "connection")) continue;
        var named = std.mem.tokenizeAny(u8, h.value, ", \t");
        while (named.next()) |other| if (std.ascii.eqlIgnoreCase(name, other)) return true;
    }
    return false;
}

pub const Request = struct {
    method: std.http.Method,
    uri: std.Uri,
    headers: []const std.http.Header,
    body: []u8,
};

/// The request `r` of the SUT's, to be sent to the origin `upstream`. It points
/// into both. `UnknownMethod` and `InvalidHeader` say that `r` is none that
/// can be sent.
pub fn requestOf(arena: std.mem.Allocator, upstream: []const u8, r: *const Record) !Request {
    const origin = try std.Uri.parse(upstream);
    var uri = try std.Uri.parse(r.field("url") orelse "");
    uri.scheme = origin.scheme;
    uri.host = origin.host;
    uri.port = origin.port;
    var headers: std.ArrayList(std.http.Header) = .empty;
    for (r.headers) |h| {
        // `std.http.Client` asserts these.
        if (h.name.len == 0 or std.mem.findAny(u8, h.name, ":\r\n") != null or std.mem.findAny(u8, h.value, "\r\n") != null) return error.InvalidHeader;
        if (std.ascii.eqlIgnoreCase(h.name, "host") or std.ascii.eqlIgnoreCase(h.name, "content-length") or ofConnection(h.name, r.headers)) continue;
        try headers.append(arena, .{ .name = h.name, .value = h.value });
    }
    const method = std.meta.stringToEnum(std.http.Method, r.field("method") orelse "") orelse return error.UnknownMethod;
    // `std.http.Client` gives the length of the others.
    if (!method.requestHasBody() and r.body.len > 0) try headers.append(arena, .{ .name = "content-length", .value = try arena.print("{d}", .{r.body.len}) });
    return .{
        .method = method,
        .uri = uri,
        .headers = headers.items,
        .body = try arena.dupe(u8, r.body),
    };
}

/// What the upstream responds to `request`, a record in `arena` whose body is
/// at most `limit` bytes long. Sets `reached` once it is connected, with its
/// TLS.
pub fn send(gpa: std.mem.Allocator, io: std.Io, arena: std.mem.Allocator, request: Request, limit: usize, reached: *std.atomic.Value(bool)) !*Record {
    var client: std.http.Client = .{ .allocator = gpa, .io = io, .read_buffer_size = head_limit };
    defer client.deinit();
    const authorized = for (request.headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "authorization")) break true;
    } else false;
    var req = try client.request(request.method, request.uri, .{
        .redirect_behavior = .unhandled,
        .keep_alive = false,
        .extra_headers = request.headers,
        .headers = .{
            // By default that of a user in the URL, as the SUT's client does.
            .authorization = if (authorized) .omit else .default,
            .user_agent = .omit,
            .accept_encoding = .omit,
        },
    });
    defer req.deinit();
    reached.store(true, .release);
    // Whatever the SUT asked for: the body is passed on as it is.
    req.accept_encoding = @splat(true);
    return exchange(&req, arena, request, limit) catch |err| switch (err) {
        error.ReadFailed => req.connection.?.getReadError() orelse err,
        else => err,
    };
}

fn exchange(req: *std.http.Client.Request, arena: std.mem.Allocator, request: Request, limit: usize) !*Record {
    if (request.method.requestHasBody()) try req.sendBodyComplete(request.body) else {
        // Zig 0.17.0 asserts that a DELETE, say, has no body.
        try req.sendBodilessUnflushed();
        try req.connection.?.writer().writeAll(request.body);
        try req.connection.?.flush();
    }
    var response = try req.receiveHead(&.{});
    // Of an interim response (RFC 9110, §15.2) the SUT is told nothing: there
    // is one record for a request. `std.http` skips the 100 alone.
    while (response.head.status.class() == .informational) {
        // No `Upgrade` is passed on, and no HTTP follows it.
        if (response.head.status == .switching_protocols) return error.UnaskedUpgrade;
        response = try req.receiveHead(&.{});
    }

    var all: std.ArrayList(Pair) = .empty;
    var it = response.head.iterateHeaders();
    while (it.next()) |h| try all.append(arena, .{ .name = try arena.dupe(u8, h.name), .value = try arena.dupe(u8, h.value) });
    var headers: std.ArrayList(Pair) = .empty;
    for (all.items) |h| if (!ofConnection(h.name, all.items)) try headers.append(arena, h);

    const status = response.head.status;
    // Of the two, a length says nothing beside chunks.
    const length = if (response.head.transfer_encoding == .none) response.head.content_length else null;
    // These have no body, whatever length their headers give.
    const bodiless = request.method == .HEAD or status == .no_content or status == .not_modified;
    const body = if (bodiless) "" else response.reader(&.{}).allocRemaining(arena, .limited(limit)) catch |err| switch (err) {
        error.ReadFailed => return response.bodyErr() orelse err,
        else => return err,
    };
    // `std.http` takes a body that ends early for a whole one.
    if (!bodiless and length != null and body.len != length.?) return error.ResponseCutShort;
    const record = try arena.create(Record);
    record.* = .{
        .channel = "",
        .driver = .http,
        .op = "response",
        .correlation = null,
        .headers = headers.items,
        .status = @backingInt(status),
        .body = body,
        .size = body.len,
    };
    return record;
}

// ---------------------------------------------------------------------------

const testing = std.testing;

/// A server on loopback that takes one connection, keeps what it is sent and
/// answers with the bytes `answer`.
pub const TestUpstream = struct {
    listener: std.Io.net.Server,
    answer: []const u8,
    /// It answers once this is set.
    release: std.Io.Event = .unset,
    /// When it began to answer, in ms of the awake clock.
    answered_ms: i64 = 0,
    got: std.ArrayList(u8) = .empty,
    serving: ?std.Io.Future(void) = null,
    url_buf: [32]u8 = undefined,

    /// Its origin.
    pub fn start(up: *TestUpstream, answer: []const u8) ![]const u8 {
        const any: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        up.* = .{ .listener = try any.listen(testing.io, .{}), .answer = answer };
        up.serving = try testing.io.concurrent(serve, .{up});
        return std.mem.print(&up.url_buf, "http://127.0.0.1:{d}", .{up.listener.socket.address.getPort()});
    }

    pub fn stop(up: *TestUpstream) void {
        if (up.serving) |*task| task.cancel(testing.io);
        up.listener.deinit(testing.io);
        up.got.deinit(testing.allocator);
    }

    /// What it was sent, once it has answered.
    fn received(up: *TestUpstream) []const u8 {
        up.serving.?.await(testing.io);
        up.serving = null;
        return up.got.items;
    }

    fn serve(up: *TestUpstream) void {
        const conn = up.listener.accept(testing.io) catch return;
        defer conn.close(testing.io);
        up.converse(conn) catch {};
    }

    fn converse(up: *TestUpstream, conn: std.Io.net.Stream) !void {
        var buf: [4096]u8 = undefined;
        var reader = conn.reader(testing.io, &buf);
        var length: usize = 0;
        while (true) {
            const line = try reader.interface.takeDelimiterInclusive('\n');
            try up.got.appendSlice(testing.allocator, line);
            if (std.mem.eql(u8, line, "\r\n")) break;
            if (std.mem.cutPrefix(u8, line, "content-length: ")) |n| length = try std.fmt.parseInt(usize, std.mem.trimEnd(u8, n, "\r\n"), 10);
        }
        try up.got.appendSlice(testing.allocator, try reader.interface.take(length));
        try up.release.wait(testing.io);
        var writer = conn.writer(testing.io, &.{});
        up.answered_ms = std.Io.Timestamp.now(testing.io, .awake).toMilliseconds();
        try writer.interface.writeAll(up.answer);
    }
};

fn testRequest(method: []const u8, url: []const u8, headers: []const Pair, body: []const u8, fields: *[2]Pair) Record {
    fields.* = .{ .{ .name = "method", .value = method }, .{ .name = "url", .value = url } };
    return .{ .channel = "idp", .driver = .http_client, .op = "request", .correlation = null, .fields = fields, .headers = headers, .body = body };
}

/// Forwards `r` to an upstream that answers `answer`: what that was sent, with
/// PORT for its port, and what came back. Both in `arena`.
fn forwarded(arena: std.mem.Allocator, r: Record, answer: []const u8) !struct { []const u8, anyerror!*Record } {
    var up: TestUpstream = undefined;
    const origin = try up.start(answer);
    defer up.stop();
    up.release.set(testing.io);
    var reached: std.atomic.Value(bool) = .init(false);
    const got = send(testing.allocator, testing.io, arena, try requestOf(arena, origin, &r), 1000, &reached);
    try testing.expect(reached.load(.acquire));
    const port = origin["http://127.0.0.1".len..];
    return .{ try std.mem.replaceOwned(u8, arena, up.received(), port, ":PORT"), got };
}

test "a forward changes the origin alone, and leaves out what is of one connection" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fields: [2]Pair = undefined;

    const sent, const got = try forwarded(arena, testRequest("POST", "https://idp.test:8443/a%20b/token?x=1&y=%2F", &.{
        .{ .name = "Host", .value = "idp.test:8443" },
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "content-length", .value = "999" },
        .{ .name = "Connection", .value = "keep-alive, X-Hop" },
        .{ .name = "x-hop", .value = "1" },
        .{ .name = "TE", .value = "trailers" },
        .{ .name = "Authorization", .value = "Bearer t" },
        .{ .name = "x-twice", .value = "1" },
        .{ .name = "x-twice", .value = "2" },
    }, "{\"a\":1}", &fields), "HTTP/1.1 201 Created\r\nX-A: 1\r\nContent-Length: 2\r\nConnection: close, X-Hop\r\nX-Hop: 1\r\nSet-Cookie: a\r\nSet-Cookie: b\r\n\r\nok");
    try testing.expectEqualStrings("POST /a%20b/token?x=1&y=%2F HTTP/1.1\r\n" ++
        "host: 127.0.0.1:PORT\r\n" ++
        "connection: close\r\n" ++
        "content-length: 7\r\n" ++
        "Content-Type: application/json\r\n" ++
        "Authorization: Bearer t\r\n" ++
        "x-twice: 1\r\n" ++
        "x-twice: 2\r\n" ++
        "\r\n{\"a\":1}", sent);
    const response = try got;
    try testing.expectEqual(201, response.status);
    try testing.expectEqualStrings("ok", response.body);
    try testing.expectEqual(4, response.headers.len);
    for ([_]Pair{ .{ .name = "X-A", .value = "1" }, .{ .name = "Content-Length", .value = "2" }, .{ .name = "Set-Cookie", .value = "a" }, .{ .name = "Set-Cookie", .value = "b" } }, response.headers) |wanted, h| {
        try testing.expectEqualStrings(wanted.name, h.name);
        try testing.expectEqualStrings(wanted.value, h.value);
    }
}

test "a response is passed on as it is: a redirect, a failure, a compressed body, one in chunks and none" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]struct { method: []const u8 = "GET", answer: []const u8, status: u16, body: []const u8, header: ?Pair = null }{
        .{ .answer = "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:1/x\r\nContent-Length: 0\r\n\r\n", .status = 302, .body = "", .header = .{ .name = "location", .value = "http://127.0.0.1:1/x" } },
        .{ .answer = "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 4\r\n\r\ndown", .status = 503, .body = "down" },
        .{ .answer = "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: 4\r\n\r\n\x1f\x8b\x08\x00", .status = 200, .body = "\x1f\x8b\x08\x00", .header = .{ .name = "content-encoding", .value = "gzip" } },
        .{ .answer = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n2\r\nde\r\n0\r\n\r\n", .status = 200, .body = "abcde" },
        .{ .answer = "HTTP/1.1 200 OK\r\n\r\nto the end", .status = 200, .body = "to the end" },
        .{ .answer = "HTTP/1.1 304 Not Modified\r\nContent-Length: 9\r\n\r\n", .status = 304, .body = "", .header = .{ .name = "content-length", .value = "9" } },
        .{ .answer = "HTTP/1.1 204 No Content\r\n\r\n", .status = 204, .body = "" },
        .{ .method = "HEAD", .answer = "HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\n", .status = 200, .body = "", .header = .{ .name = "content-length", .value = "9" } },
        .{ .method = "DELETE", .answer = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok", .status = 200, .body = "ok" },
    }) |case| {
        var fields: [2]Pair = undefined;
        _, const got = try forwarded(arena, testRequest(case.method, "http://idp.test/", &.{}, "", &fields), case.answer);
        const response = try got;
        try testing.expectEqual(case.status, response.status);
        try testing.expectEqualStrings(case.body, response.body);
        try testing.expectEqual(null, response.header("transfer-encoding"));
        if (case.header) |h| try testing.expectEqualStrings(h.value, response.header(h.name).?);
    }
}

test "an interim response is not the response: that is the final one, whole" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const hints = "HTTP/1.1 103 Early Hints\r\nLink: </a.css>; rel=preload\r\nX-A: hint\r\n\r\n";
    for ([_][]const u8{
        "HTTP/1.1 503 Service Unavailable\r\nX-A: 1\r\nContent-Length: 4\r\n\r\ndown",
        "HTTP/1.1 200 OK\r\nX-A: 1\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n0\r\n\r\n",
        "HTTP/1.1 204 No Content\r\nX-A: 1\r\n\r\n",
    }) |final| {
        var fields: [2]Pair = undefined;
        _, const alone = try forwarded(arena, testRequest("GET", "http://idp.test/", &.{}, "", &fields), final);
        for ([_][]const u8{ hints, "HTTP/1.1 100 Continue\r\n\r\n" ++ hints ++ "HTTP/1.1 102 Processing\r\n\r\n" ++ hints }) |interim| {
            _, const after = try forwarded(arena, testRequest("GET", "http://idp.test/", &.{}, "", &fields), try std.mem.concat(arena, u8, &.{ interim, final }));
            try testing.expectEqualDeep((try alone).*, (try after).*);
        }
    }
    // One that no final response follows, and one that ends the HTTP.
    for ([_]struct { []const u8, anyerror }{
        .{ hints, error.HttpConnectionClosing },
        .{ "HTTP/1.1 101 Switching Protocols\r\nUpgrade: x\r\n\r\nx", error.UnaskedUpgrade },
    }) |case| {
        var fields: [2]Pair = undefined;
        _, const got = try forwarded(arena, testRequest("GET", "http://idp.test/", &.{}, "", &fields), case[0]);
        try testing.expectError(case[1], got);
    }
}

test "a body goes with any method, a user in the URL as Authorization, and no header that was not there" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ok = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n";
    const start = "host: 127.0.0.1:PORT\r\n";
    for ([_]struct { method: []const u8, url: []const u8 = "http://idp.test", body: []const u8 = "", sent: []const u8 }{
        .{ .method = "GET", .sent = "GET / HTTP/1.1\r\n" ++ start ++ "connection: close\r\n\r\n" },
        .{ .method = "DELETE", .body = "x", .sent = "DELETE / HTTP/1.1\r\n" ++ start ++ "connection: close\r\ncontent-length: 1\r\n\r\nx" },
        .{ .method = "POST", .sent = "POST / HTTP/1.1\r\n" ++ start ++ "connection: close\r\ncontent-length: 0\r\n\r\n" },
        .{ .method = "GET", .url = "http://u:p@idp.test/", .sent = "GET / HTTP/1.1\r\n" ++ start ++ "authorization: Basic dTpw\r\nconnection: close\r\n\r\n" },
    }) |case| {
        var fields: [2]Pair = undefined;
        const sent, const got = try forwarded(arena, testRequest(case.method, case.url, &.{}, case.body, &fields), ok);
        _ = try got;
        try testing.expectEqualStrings(case.sent, sent);
    }
}

test "what cannot be sent is refused before it is, and a response cut short or too long is an error" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fields: [2]Pair = undefined;
    try testing.expectError(error.UnknownMethod, requestOf(arena, "http://a", &testRequest("FETCH", "http://idp.test/", &.{}, "", &fields)));
    for ([_]Pair{ .{ .name = "", .value = "" }, .{ .name = "a:b", .value = "" }, .{ .name = "a", .value = "1\r\nb: 2" } }) |header|
        try testing.expectError(error.InvalidHeader, requestOf(arena, "http://a", &testRequest("GET", "http://idp.test/", &.{header}, "", &fields)));
    const long = "HTTP/1.1 200 OK\r\nContent-Length: 2000\r\n\r\n" ++ @as([2000]u8, @splat('a'));
    for ([_][]const u8{ "", "HTTP/1.1 200", "HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\nshort", "HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\n", "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n9\r\nshort", "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nshort\r\n", long }) |answer| {
        _, const got = try forwarded(arena, testRequest("GET", "http://idp.test/", &.{}, "", &fields), answer);
        if (got) |response| {
            std.debug.print("{s}\nis {d} {s}\n", .{ answer, response.status, response.body });
            return error.TestExpectedError;
        } else |err| if (answer.len == long.len) try testing.expectEqual(error.StreamTooLong, err);
    }
}
