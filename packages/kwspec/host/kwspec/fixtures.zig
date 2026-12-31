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
//! spec package's `fixtures/`. A program that names one without a line in the
//! index there does not compile, but both may change after that. So the
//! harness, which runs in the package's directory, reads the index and all of
//! them before it starts a SUT: one that is gone, or that is not the file its
//! line is of, would make a spec say something of the SUT that is not so.

const std = @import("std");
const core = @import("kw-core");
const capture = @import("capture.zig");
const records = @import("records.zig");

const Pair = records.Pair;

const dir = "fixtures/";
const index = dir ++ capture.index_name;

/// What a fixture answers a request with.
pub const Response = struct {
    status: u16,
    /// Without those that the file has only a fingerprint of.
    headers: []const Pair,
    body: []const u8,
};

const Fixture = struct {
    name: []const u8,
    /// Once it is read.
    response: ?Response = null,
};

/// It has all that is here, for as long as the harness runs.
var arena: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
var fixtures: std.ArrayList(Fixture) = .empty;

/// The program names the fixture `name`.
pub fn add(name: []const u8) error{OutOfMemory}!void {
    const a = arena.allocator();
    try fixtures.append(a, .{ .name = try a.dupe(u8, name) });
}

/// Reads each of them from `package`, the spec package's directory, and the
/// index there. Null, or a line for each that does not do.
pub fn read(io: std.Io, package: std.Io.Dir) error{OutOfMemory}!?[]const u8 {
    if (fixtures.items.len == 0) return null;
    const a = arena.allocator();
    const lines: anyerror![]const u8 = package.readFileAlloc(io, index, a, .unlimited);
    var wrong: std.ArrayList(u8) = .empty;
    for (fixtures.items) |*f| {
        const path = try a.print(dir ++ "{s}" ++ capture.extension, .{f.name});
        const why = try load(a, io, package, lines, path, f) orelse continue;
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

/// Reads the file `path` of `package`, that of `f`, whose line is in `lines`,
/// the index. Null, or what is wrong with it.
fn load(a: std.mem.Allocator, io: std.Io, package: std.Io.Dir, lines: anyerror![]const u8, path: []const u8, f: *Fixture) error{OutOfMemory}!?[]const u8 {
    const text = lines catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return try a.print("has no line in " ++ index ++ ", which cannot be read: {t}", .{err}),
    };
    const wanted = lineOf(text, f.name) orelse return "has no line in " ++ index;
    const bytes = package.readFileAlloc(io, path, a, .unlimited) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return try a.print("cannot be read: {t}", .{err}),
    };
    const blake3 = capture.hashOf(bytes);
    if (!std.mem.eql(u8, &blake3, wanted))
        return try a.print("is not the one that " ++ index ++ " has a line for: its BLAKE3 is {s}, not {s}", .{ &blake3, wanted });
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

/// The BLAKE3 hash of the line that `text`, an index, has for `name`; null when
/// it has none, or one that is cut short. A checkout may have made its line
/// ends CR LF. The extension takes the same lines (`hasLine` in
/// ext/kwspec/fixtures.zig).
fn lineOf(text: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const of, const blake3 = std.mem.cutScalar(u8, std.mem.trimEnd(u8, line, "\r"), '\t') orelse continue;
        if (std.mem.eql(u8, of, name) and blake3.len == 64 and std.mem.findNone(u8, blake3, "0123456789abcdef") == null) return blake3;
    }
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
    const page_hash = capture.hashOf(try tmp.dir.readFileAlloc(testing.io, "fixtures/page.kwrc", a, .unlimited));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = index, .data = try a.print("idp/token\t{s}\r\npage\t{s}\r\n", .{ &capture.hashOf(written.file), &page_hash }) });
    try add("idp/token");
    try add("page");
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
        .{ .name = "edited", .bytes = flipped, .of = good, .why = try a.print("is not the one that fixtures/kwspec.fixtures has a line for: its BLAKE3 is {s}, not {s}", .{ &capture.hashOf(flipped), &capture.hashOf(good) }) },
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
    var lines: std.ArrayList(u8) = .empty;
    for (cases) |case| {
        if (case.bytes) |bytes| try tmp.dir.writeFile(testing.io, .{ .sub_path = try a.print("fixtures/{s}.kwrc", .{case.name}), .data = bytes });
        try add(case.name);
        try lines.print(a, "{s}\t{s}\n", .{ case.name, &capture.hashOf(case.of orelse case.bytes orelse "") });
        const why = case.why orelse continue;
        try wanted.print(a, "{s}harness error: the fixture fixtures/{s}.kwrc {s}", .{ if (wanted.items.len > 0) "\n" else "", case.name, why });
    }
    try tmp.dir.writeFile(testing.io, .{ .sub_path = index, .data = lines.items });
    try testing.expectEqualStrings(wanted.items, (try read(testing.io, tmp.dir)).?);
    for (cases) |case| try testing.expectEqual(case.why == null, responseOf(case.name) != null);

    forget();
    try add("a/directory");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = index, .data = try a.print("a/directory\t{s}\n", .{&capture.hashOf("")}) });
    try testing.expect(std.mem.startsWith(u8, (try read(testing.io, tmp.dir)).?, "harness error: the fixture fixtures/a/directory.kwrc cannot be read: "));
}

test "a fixture is held to the line that the index has when the harness starts" {
    defer forget();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const good = try recordingOf(a, "http-client", &.{ .request, .response });
    const hash = capture.hashOf(good);
    const other = capture.hashOf("other");
    try tmp.dir.createDirPath(testing.io, "fixtures/a");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "fixtures/a/b.kwrc", .data = good });
    const none = "has no line in fixtures/kwspec.fixtures";
    const Case = struct { index: ?[]const u8, why: ?[]const u8 };
    // The file is the same in all.
    for ([_]Case{
        .{ .index = try a.print("a/b\t{s}\n", .{&hash}), .why = null },
        .{ .index = try a.print("a\t{s}\na/b\t{s}", .{ &other, &hash }), .why = null },
        .{ .index = try a.print("a/b\t{s}\n", .{&other}), .why = try a.print("is not the one that fixtures/kwspec.fixtures has a line for: its BLAKE3 is {s}, not {s}", .{ &hash, &other }) },
        .{ .index = null, .why = none ++ ", which cannot be read: FileNotFound" },
        .{ .index = "", .why = none },
        .{ .index = try a.print("a/b/c\t{s}\nb\t{s}\na/B\t{s}\n", .{ &hash, &hash, &hash }), .why = none },
        .{ .index = try a.print("a/b\t{s}\n", .{hash[0..63]}), .why = none },
        .{ .index = try a.print("a/b {s}\n", .{&hash}), .why = none },
    }) |case| {
        forget();
        try add("a/b");
        if (case.index) |text| try tmp.dir.writeFile(testing.io, .{ .sub_path = index, .data = text }) else try tmp.dir.deleteFile(testing.io, index);
        const got = try read(testing.io, tmp.dir);
        if (case.why) |why| try testing.expectEqualStrings(try a.print("harness error: the fixture fixtures/a/b.kwrc {s}", .{why}), got.?) else try testing.expectEqual(null, got);
        try testing.expectEqual(case.why == null, responseOf("a/b") != null);
    }
}
