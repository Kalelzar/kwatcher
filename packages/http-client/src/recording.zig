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

//! http-client's KWRC v4 ops (kw-core `src/utils/KWRC.md`, KWSPEC design
//! §9.3): `request` (the SUT's outbound call), and `response` or `error`
//! (what answered it, naming the request's span). `write` encodes one
//! record through core's `Recorder`, `next` decodes one through core's
//! `Reader`; `RecordingTransport` (`recording_transport.zig`) writes a
//! mount's calls with them.
//!
//! Every record's correlation id is the one of the event behind the call:
//! the id the request's `x-correlation-id` header carries.

const std = @import("std");
const core = @import("kw-core");
const WireHeader = @import("request.zig").Header;

/// The driver name in a recording's header.
pub const driver_name = "http-client";

/// Op numbers are the enum's values: append only.
pub const Ops = enum(u16) {
    /// Never written; a reader refuses it.
    unknown = 0,
    request = 1,
    response = 2,
    @"error" = 3,
};

pub const Recorder = core.recorder.Recorder(Ops);
pub const Reader = core.reader.Reader(Ops);

/// One recorded header.
pub const Header = struct {
    name: []const u8,
    /// The value; for a redacted header, KWEV's fingerprint of it
    /// (`.{.len=N,.blake3="<hex>"}`, kw-core `redact`), never the value.
    value: []const u8,
    redacted: bool = false,
};

pub const Request = struct {
    method: std.http.Method,
    /// The whole URL, query included.
    url: []const u8,
    headers: []const Header,
    /// null: the request had no body (`""` is an empty one).
    body: ?[]const u8,
    /// The route's name: its `@name`, or its declaration.
    route: []const u8,
    /// A byte for each of `headers`, 1 for one the route marks secret. Only
    /// the test client's records have it, whose values are not redacted.
    secrets: ?[]const u8 = null,
};

pub const Response = struct {
    /// The span of the request this answers.
    span: u64,
    status: std.http.Status,
    headers: []const Header,
    body: []const u8,
};

/// Why an exchange got no response.
pub const ErrorKind = enum(u8) {
    /// The upstream refused the connection.
    refused = 0,
    /// No response in time.
    timeout = 1,
    /// Anything else (DNS, TLS, a dropped connection, a redirect refused).
    other = 2,

    pub fn of(err: anyerror) ErrorKind {
        return switch (err) {
            error.ConnectionRefused => .refused,
            error.Timeout, error.ConnectionTimedOut, error.WouldBlock => .timeout,
            else => .other,
        };
    }

    /// The error a transport returns for this kind: `of` gives the kind
    /// back. The test client (`test_transport.zig`) returns it for a
    /// harness's `error` record.
    pub fn toError(kind: ErrorKind) anyerror {
        return switch (kind) {
            .refused => error.ConnectionRefused,
            .timeout => error.Timeout,
            .other => error.ConnectionResetByPeer,
        };
    }
};

pub const Failure = struct {
    /// The span of the request this answers.
    span: u64,
    kind: ErrorKind,
};

pub const Record = union(enum) {
    request: Request,
    response: Response,
    @"error": Failure,
};

/// A record as read: the record and the correlation id it carries.
pub const Entry = struct {
    /// Opaque bytes, borrowed from the reader's buffer.
    correlation: []const u8,
    record: Record,
};

/// Writes one record caused by the event whose correlation id is
/// `correlation`. Nothing reaches the recorder's writer unless the whole
/// record is encoded (`Recorder.end`).
pub fn write(rec: *Recorder, correlation: []const u8, record: Record) !void {
    switch (record) {
        .request => |r| {
            try rec.begin(.request, correlation);
            try rec.str(@tagName(r.method));
            try rec.str(r.url);
            try writeHeaders(rec, r.headers);
            try rec.strOpt(r.body);
            try rec.str(r.route);
            if (r.secrets) |marks| try rec.str(marks);
        },
        .response => |r| {
            try rec.begin(.response, correlation);
            try rec.int(u64, r.span);
            try rec.int(u16, @backingInt(r.status));
            try writeHeaders(rec, r.headers);
            try rec.str(r.body);
        },
        .@"error" => |r| {
            try rec.begin(.@"error", correlation);
            try rec.int(u64, r.span);
            try rec.int(u8, @backingInt(r.kind));
        },
    }
    try rec.end();
}

/// `u32` count, then each header: name `str`, redacted `u8` (0/1), value `str`.
fn writeHeaders(rec: *Recorder, headers: []const Header) !void {
    if (headers.len > std.math.maxInt(u32)) return error.FieldTooLong;
    try rec.int(u32, @intCast(headers.len));
    for (headers) |h| {
        try rec.str(h.name);
        try rec.int(u8, @intFromBool(h.redacted));
        try rec.str(h.value);
    }
}

/// Reads the recording's header: a v4 recording of this driver.
pub fn readHeader(r: *Reader) !core.recorder.RecordingHeader {
    const h = try r.header();
    if (h.version != 4 or !std.mem.eql(u8, h.driver, driver_name)) return error.InvalidRecording;
    return h;
}

/// The next record, or null at the end of the recording. Strings borrow
/// from the reader's buffer; header lists are allocated in `allocator`.
/// Records of ops this reader doesn't know are skipped (core's reader).
pub fn next(r: *Reader, allocator: std.mem.Allocator) !?Entry {
    const rec = try r.next() orelse return null;
    // Fields are read in their recorded order, one statement each.
    const record: Record = switch (rec.op) {
        .unknown => return error.InvalidRecording,
        .request => blk: {
            const method = std.meta.stringToEnum(std.http.Method, try r.str()) orelse return error.InvalidRecording;
            const url = try r.str();
            const headers = try readHeaders(r, allocator);
            errdefer allocator.free(headers);
            const body = try r.strOpt();
            const route = try r.str();
            const secrets = if (r.point < r.record_end.?) try r.str() else null;
            break :blk .{ .request = .{ .method = method, .url = url, .headers = headers, .body = body, .route = route, .secrets = secrets } };
        },
        .response => blk: {
            const span = try r.int(u64);
            const status = try r.int(u16);
            if (status > std.math.maxInt(u10)) return error.InvalidRecording;
            const headers = try readHeaders(r, allocator);
            errdefer allocator.free(headers);
            const body = try r.str();
            break :blk .{ .response = .{
                .span = span,
                .status = @fromBackingInt(@as(u10, @intCast(status))),
                .headers = headers,
                .body = body,
            } };
        },
        .@"error" => blk: {
            const span = try r.int(u64);
            const kind = std.enums.fromInt(ErrorKind, try r.int(u8)) orelse return error.InvalidRecording;
            break :blk .{ .@"error" = .{ .span = span, .kind = kind } };
        },
    };
    return .{ .correlation = rec.correlation, .record = record };
}

fn readHeaders(r: *Reader, allocator: std.mem.Allocator) ![]const Header {
    const count = try r.int(u32);
    // Each header takes at least 9 bytes (two empty strings and the flag):
    // a count the record can't hold is corrupt, not an allocation to try.
    const end = r.record_end orelse return error.InvalidRecording;
    if (count > (end -| r.point) / 9) return error.InvalidRecording;
    const headers = try allocator.alloc(Header, count);
    errdefer allocator.free(headers);
    for (headers) |*h| {
        const name = try r.str();
        const redacted = switch (try r.int(u8)) {
            0 => false,
            1 => true,
            else => return error.InvalidRecording,
        };
        h.* = .{ .name = name, .value = try r.str(), .redacted = redacted };
    }
    return headers;
}

/// The longest fingerprint `redact` writes: `.{.len=<u64>,.blake3="<64 hex>"}`.
const max_fingerprint = ".{.len=,.blake3=\"\"}".len + 20 + 64;

/// The recorded form of wire headers, allocated in `allocator`: a secret
/// header's value becomes KWEV's fingerprint of it, the way KWEV records a
/// `Redacted` route argument (kw-core `redact`).
pub fn fromWire(allocator: std.mem.Allocator, headers: []const WireHeader) ![]Header {
    const out = try allocator.alloc(Header, headers.len);
    for (headers, out) |h, *o| {
        o.* = .{ .name = h.name, .value = h.value };
        if (h.secret) {
            var buf: [max_fingerprint]u8 = undefined;
            var w = std.Io.Writer.fixed(&buf);
            core.redact.serialize(core.redact.Redacted([]const u8).init(h.value), .{ .whitespace = false }, &w) catch unreachable;
            o.value = try allocator.dupe(u8, w.buffered());
            o.redacted = true;
        }
    }
    return out;
}

test "each op round trips" {
    const a = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var rec = try Recorder.init(std.testing.io, a, &out.writer, driver_name);
    defer rec.deinit();

    const cause: [48]u8 = @splat(0x5A); // 48 bytes: no width is assumed
    const headers = [_]Header{
        .{ .name = "accept", .value = "application/json" },
        .{ .name = "authorization", .value = ".{.len=3,.blake3=\"00\"}", .redacted = true },
    };
    const records = [_]Record{
        .{ .request = .{ .method = .POST, .url = "http://upstream.test/a?b=c", .headers = &headers, .body = "{}", .route = "create" } },
        .{ .request = .{ .method = .GET, .url = "http://upstream.test/", .headers = &.{}, .body = null, .route = "GET /" } },
        .{ .request = .{ .method = .PUT, .url = "http://upstream.test/x", .headers = &.{}, .body = "", .route = "put" } },
        .{ .request = .{ .method = .GET, .url = "http://upstream.test/", .headers = &headers, .body = null, .route = "get", .secrets = &.{ 0, 1 } } },
        .{ .response = .{ .span = 0xABCDEF, .status = .not_found, .headers = &headers, .body = "{\"ok\":false}" } },
        .{ .response = .{ .span = 0, .status = @fromBackingInt(599), .headers = &.{}, .body = "" } },
        .{ .@"error" = .{ .span = 7, .kind = .refused } },
        .{ .@"error" = .{ .span = 8, .kind = .timeout } },
        .{ .@"error" = .{ .span = 9, .kind = .other } },
    };
    for (records) |r| try write(&rec, &cause, r);

    var reader: Reader = .{ .buffer = out.written(), .allocator = a };
    const h = try readHeader(&reader);
    try std.testing.expectEqualStrings(driver_name, h.driver);
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    for (records) |want| {
        const got = (try next(&reader, arena.allocator())) orelse return error.RecordMissing;
        try std.testing.expectEqualSlices(u8, &cause, got.correlation);
        try std.testing.expectEqualDeep(want, got.record);
    }
    try std.testing.expectEqual(null, try next(&reader, arena.allocator()));
}

test "a recording of another driver, or an `unknown` record, is refused" {
    const a = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var rec = try Recorder.init(std.testing.io, a, &out.writer, "amqp");
    defer rec.deinit();
    var reader: Reader = .{ .buffer = out.written(), .allocator = a };
    try std.testing.expectError(error.InvalidRecording, readHeader(&reader));

    var out2: std.Io.Writer.Allocating = .init(a);
    defer out2.deinit();
    var rec2 = try Recorder.init(std.testing.io, a, &out2.writer, driver_name);
    defer rec2.deinit();
    try rec2.begin(.unknown, "x");
    try rec2.end();
    var reader2: Reader = .{ .buffer = out2.written(), .allocator = a };
    _ = try readHeader(&reader2);
    try std.testing.expectError(error.InvalidRecording, next(&reader2, a));
}

test "a header count the record cannot hold is invalid, not an allocation" {
    const a = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var rec = try Recorder.init(std.testing.io, a, &out.writer, driver_name);
    defer rec.deinit();
    try rec.begin(.response, "x");
    try rec.int(u64, 1);
    try rec.int(u16, 200);
    try rec.int(u32, std.math.maxInt(u32));
    try rec.end();
    var reader: Reader = .{ .buffer = out.written(), .allocator = a };
    _ = try readHeader(&reader);
    try std.testing.expectError(error.InvalidRecording, next(&reader, a));
}

test "a secret header is recorded as KWEV's fingerprint of its value" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const token = "Bearer MARKER-DO-NOT-RECORD";
    const recorded = try fromWire(arena.allocator(), &.{
        .{ .name = "Authorization", .value = token, .secret = true },
        .{ .name = "x-trace", .value = "visible" },
    });
    try std.testing.expect(recorded[0].redacted);
    try std.testing.expect(std.mem.find(u8, recorded[0].value, "MARKER") == null);
    // The bytes KWEV writes for a `Redacted([]const u8)` route argument.
    var buf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try core.redact.serialize(
        struct { v: core.redact.Redacted([]const u8) }{ .v = .init(token) },
        .{ .whitespace = false, .emit_default_optional_fields = false },
        &w,
    );
    try std.testing.expectEqualStrings(
        w.buffered()[".{.v=".len .. w.buffered().len - 1],
        recorded[0].value,
    );
    try std.testing.expectEqualDeep(Header{ .name = "x-trace", .value = "visible" }, recorded[1]);
}
