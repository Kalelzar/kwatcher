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

//! `(respond-recorded NAME)` (KWSPEC design §10.4): the responses of the
//! program's fixtures, the files that `--capture` (capture.zig) wrote to the
//! spec package's `fixtures/`. The extension has the BLAKE3 hash of each from
//! the index there when it compiles the program, and the harness, which runs in
//! the package's directory, reads them all before it starts a SUT: one that is
//! gone, or that is another file by now, would make a spec say something of the
//! SUT that is not so.

const std = @import("std");
const core = @import("kw-core");
const capture = @import("capture.zig");
const records = @import("records.zig");

const Pair = records.Pair;

const dir = "fixtures/";

/// What a fixture answers a request with.
pub const Response = struct {
    status: u16,
    /// Without those that the file has only a fingerprint of.
    headers: []const Pair,
    body: []const u8,
};

const Fixture = struct {
    name: []const u8,
    blake3: []const u8,
    /// Once it is read.
    response: ?Response = null,
};

/// It has all that is here, for as long as the harness runs.
var arena: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
var fixtures: std.ArrayList(Fixture) = .empty;

/// The program names the fixture `name`, whose line in the index has `blake3`.
pub fn add(name: []const u8, blake3: []const u8) error{OutOfMemory}!void {
    const a = arena.allocator();
    try fixtures.append(a, .{ .name = try a.dupe(u8, name), .blake3 = try a.dupe(u8, blake3) });
}

/// Reads each of them from `package`, the spec package's directory. Null, or a
/// line for each that does not do.
pub fn read(io: std.Io, package: std.Io.Dir) error{OutOfMemory}!?[]const u8 {
    const a = arena.allocator();
    var wrong: std.ArrayList(u8) = .empty;
    for (fixtures.items) |*f| {
        const path = try a.print(dir ++ "{s}" ++ capture.extension, .{f.name});
        const why = try load(a, io, package, path, f) orelse continue;
        try wrong.print(a, "{s}harness error: the fixture {s} {s}", .{ if (wrong.items.len > 0) "\n" else "", path, why });
    }
    return if (wrong.items.len > 0) wrong.items else null;
}

/// The response of the fixture `name`; null when none of that name was read.
pub fn responseOf(name: []const u8) ?Response {
    return for (fixtures.items) |f| {
        if (std.mem.eql(u8, f.name, name)) break f.response;
    } else null;
}

/// Reads the file `path` of `package`, that of `f`. Null, or what is wrong with it.
fn load(a: std.mem.Allocator, io: std.Io, package: std.Io.Dir, path: []const u8, f: *Fixture) error{OutOfMemory}!?[]const u8 {
    const bytes = package.readFileAlloc(io, path, a, .unlimited) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return try a.print("cannot be read: {t}", .{err}),
    };
    const blake3 = capture.hashOf(bytes);
    if (!std.mem.eql(u8, &blake3, f.blake3))
        return try a.print("is not the one that " ++ dir ++ capture.index_name ++ " had a line for when this harness was built: its BLAKE3 is {s}, not {s}", .{ &blake3, f.blake3 });
    var r: Reader = .{ .buffer = bytes, .allocator = a };
    const none = "is no recording of one exchange, as `--capture` writes it";
    const header = r.header() catch return none;
    if (header.version != 4) return none;
    const driver = comptime records.Driver.http_client.wireName();
    if (!std.mem.eql(u8, header.driver, driver))
        return try a.print("is a recording of the driver {s}, and `respond-recorded` answers with one of " ++ driver, .{header.driver});
    f.response = exchange(a, &r) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return none,
    };
    return null;
}

const Reader = core.reader.Reader(records.HttpClientOps);

/// The response of the one exchange that `r` has, a request and then that.
fn exchange(a: std.mem.Allocator, r: *Reader) !Response {
    const request = try r.next() orelse return error.InvalidRecording;
    if (request.op != .request) return error.InvalidRecording;
    const response = try r.next() orelse return error.InvalidRecording;
    if (response.op != .response) return error.InvalidRecording;
    _ = try r.int(u64); // the span
    const status = try r.int(u16);
    var headers: std.ArrayList(Pair) = .empty;
    for (0..try r.int(u32)) |_| {
        const name = try r.str();
        const redacted = try r.int(u8) != 0;
        const value = try r.str();
        if (!redacted) try headers.append(a, .{ .name = name, .value = value });
    }
    const body = try r.str();
    if (try r.next() != null) return error.InvalidRecording;
    return .{ .status = status, .headers = headers.items, .body = body };
}

// ---------------------------------------------------------------------------

const testing = std.testing;

/// Of a test, at its end.
pub fn forget() void {
    fixtures = .empty;
    _ = arena.reset(.free_all);
}

/// The bytes of a recording of `driver` with the records `ops`, of which a
/// response has the headers and the body that the tests look for.
fn recordingOf(a: std.mem.Allocator, driver: []const u8, ops: []const records.HttpClientOps) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    var rec: core.recorder.Recorder(records.HttpClientOps) = try .init(testing.io, a, &out.writer, driver);
    for (ops) |op| {
        try rec.begin(op, "0123456789abcdefghijklmnopqrstuv");
        if (op == .response) {
            try rec.int(u64, 1);
            try rec.int(u16, 404);
            try rec.int(u32, 3);
            for ([_]Pair{ .{ .name = "x-a", .value = "1" }, .{ .name = "x-key", .value = ".{.len=1}", .secret = true }, .{ .name = "x-a", .value = "" } }) |h| {
                try rec.str(h.name);
                try rec.int(u8, @intFromBool(h.secret));
                try rec.str(h.value);
            }
            try rec.str("a\x00b\r\n");
        }
        try rec.end();
    }
    return out.written();
}

test "a captured exchange answers with its status, the headers that are no fingerprint, and its body" {
    defer forget();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const request: records.Record = .{ .channel = "idp", .driver = .http_client, .op = "request", .correlation = null, .fields = &.{ .{ .name = "method", .value = "POST" }, .{ .name = "url", .value = "http://idp.test/token" } }, .secrets_told = true, .body = "refresh_token=hunter2" };
    const response: records.Record = .{ .channel = "", .driver = .http, .op = "response", .correlation = null, .status = 201, .headers = &.{
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "Set-Cookie", .value = "sid=hunter2" },
        .{ .name = "Content-Length", .value = "44" },
        .{ .name = "ETag", .value = "e" },
    }, .body = "{\"access_token\":\"hunter2\",\"expires_in\": 300}" };
    const written = try capture.fileOf(a, testing.io, .{ .name = "idp/token", .redact = &.{"access_token"} }, &request, &response);
    try tmp.dir.createDirPath(testing.io, "fixtures/idp");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "fixtures/idp/token.kwrc", .data = written.file });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "fixtures/page.kwrc", .data = try recordingOf(a, "http-client", &.{ .request, .response }) });
    try add("idp/token", &capture.hashOf(written.file));
    try add("page", &capture.hashOf(try tmp.dir.readFileAlloc(testing.io, "fixtures/page.kwrc", a, .unlimited)));
    try testing.expectEqual(null, responseOf("page"));
    try testing.expectEqual(null, try read(testing.io, tmp.dir));

    const token = responseOf("idp/token").?;
    try testing.expectEqual(201, token.status);
    const Token = struct { access_token: []const u8, expires_in: u32 };
    const body = try std.json.parseFromSliceLeaky(Token, a, token.body, .{});
    try testing.expectEqualStrings(try a.print(".{{.len=7,.blake3=\"{s}\"}}", .{&capture.hashOf("hunter2")}), body.access_token);
    try testing.expectEqualDeep(@as([]const Pair, &.{
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "Content-Length", .value = try a.print("{d}", .{token.body.len}) },
        .{ .name = "ETag", .value = "e" },
    }), token.headers);

    const page = responseOf("page").?;
    try testing.expectEqual(404, page.status);
    try testing.expectEqualDeep(@as([]const Pair, &.{ .{ .name = "x-a", .value = "1" }, .{ .name = "x-a", .value = "" } }), page.headers);
    try testing.expectEqualStrings("a\x00b\r\n", page.body);
    try testing.expectEqual(null, responseOf("idp/Token"));
}

test "each fixture that is not there, is another file, or no exchange of http-client is told of, by its path" {
    defer forget();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // A program that names none needs no directory.
    try testing.expectEqual(null, try read(testing.io, tmp.dir));
    try tmp.dir.createDirPath(testing.io, "fixtures/a/directory.kwrc");

    const good = try recordingOf(a, "http-client", &.{ .request, .response });
    const none = "is no recording of one exchange, as `--capture` writes it";
    const old = try a.dupe(u8, good);
    old[4] = 3;
    const flipped = try a.dupe(u8, good);
    flipped[flipped.len - 6] ^= 1;
    const Case = struct { name: []const u8, bytes: ?[]const u8, of: ?[]const u8 = null, why: ?[]const u8 };
    const cases = [_]Case{
        .{ .name = "a/good", .bytes = good, .why = null },
        .{ .name = "a/gone", .bytes = null, .why = "cannot be read: FileNotFound" },
        .{ .name = "edited", .bytes = flipped, .of = good, .why = try a.print("is not the one that fixtures/kwspec.fixtures had a line for when this harness was built: its BLAKE3 is {s}, not {s}", .{ &capture.hashOf(flipped), &capture.hashOf(good) }) },
        .{ .name = "amqp", .bytes = try recordingOf(a, "amqp", &.{ .request, .response }), .why = "is a recording of the driver amqp, and `respond-recorded` answers with one of http-client" },
        .{ .name = "http", .bytes = try recordingOf(a, "http", &.{}), .why = "is a recording of the driver http, and `respond-recorded` answers with one of http-client" },
        // Of the same index line, and so written so.
        .{ .name = "empty", .bytes = "", .why = none },
        .{ .name = "other", .bytes = "{\"price\":200}", .why = none },
        .{ .name = "old", .bytes = old, .why = none },
        .{ .name = "torn", .bytes = flipped, .why = none },
        .{ .name = "short", .bytes = good[0 .. good.len - 1], .why = none },
        .{ .name = "nothing", .bytes = try recordingOf(a, "http-client", &.{}), .why = none },
        .{ .name = "asked", .bytes = try recordingOf(a, "http-client", &.{.request}), .why = none },
        .{ .name = "answered", .bytes = try recordingOf(a, "http-client", &.{ .response, .request }), .why = none },
        .{ .name = "two", .bytes = try recordingOf(a, "http-client", &.{ .request, .response, .request, .response }), .why = none },
    };
    var wanted: std.ArrayList(u8) = .empty;
    for (cases) |case| {
        if (case.bytes) |bytes| try tmp.dir.writeFile(testing.io, .{ .sub_path = try a.print("fixtures/{s}.kwrc", .{case.name}), .data = bytes });
        try add(case.name, &capture.hashOf(case.of orelse case.bytes orelse ""));
        const why = case.why orelse continue;
        try wanted.print(a, "{s}harness error: the fixture fixtures/{s}.kwrc {s}", .{ if (wanted.items.len > 0) "\n" else "", case.name, why });
    }
    try testing.expectEqualStrings(wanted.items, (try read(testing.io, tmp.dir)).?);
    for (cases) |case| try testing.expectEqual(case.why == null, responseOf(case.name) != null);

    forget();
    try add("a/directory", &capture.hashOf(""));
    try testing.expect(std.mem.startsWith(u8, (try read(testing.io, tmp.dir)).?, "harness error: the fixture fixtures/a/directory.kwrc cannot be read: "));
}
