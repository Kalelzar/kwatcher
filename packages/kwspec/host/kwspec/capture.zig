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

//! `--capture DIR` (KWSPEC design §10.4): each exchange that a `(passthrough
//! :capture "NAME")` names becomes `DIR/NAME.kwrc`, a KWRC v4 recording of the
//! driver http-client with its request and its response, and the index
//! `DIR/kwspec.fixtures` has a line for each such file.
//!
//! The files are made to be kept, so no credential may be in one: a header or
//! a field that is one, and each `kwspec:live` value, is there as KWRC's
//! fingerprint, its length and BLAKE3. When the request carried a credential
//! the response may have others, which only who writes the spec can name: such
//! an exchange is refused without `:redact`.
//!
//! The same exchange makes the same bytes, so that the index changes only when
//! what the upstream says does: what differs from run to run without that is
//! left out, or the same in every file (`idOf`, `captured`).

const std = @import("std");
const core = @import("kw-core");
const records = @import("records.zig");
const redact = @import("redact.zig");

const CorrelationID = core.correlation.CorrelationID;
const Pair = records.Pair;
const Record = records.Record;

const gpa = std.heap.smp_allocator;

/// What a `(passthrough :capture NAME :redact (FIELD...))` says.
pub const Wanted = struct {
    name: []const u8,
    /// The FIELDs; null without `:redact`.
    redact: ?[]const []const u8 = null,
    /// Its `on`, as `site-of` (src/kwspec.dfl) writes it.
    site: []const u8 = "",
};

/// Whether the harness was given `--capture`.
pub var asked = false;

/// What is to be written, each name once: of the last exchange that had it.
var kept: std.ArrayList(struct { name: []const u8, bytes: []const u8 }) = .empty;

/// Keeps `bytes` for the file of the exchange `name`.
pub fn keep(name: []const u8, bytes: []const u8) error{OutOfMemory}!void {
    const own = try gpa.dupe(u8, bytes);
    for (kept.items) |*k| if (std.mem.eql(u8, k.name, name)) {
        gpa.free(k.bytes);
        k.bytes = own;
        return;
    };
    try kept.append(gpa, .{ .name = try gpa.dupe(u8, name), .bytes = own });
}

pub const extension = ".kwrc";
pub const index_name = "kwspec.fixtures";

/// What the index has of a file of `bytes`: its BLAKE3 hash.
pub fn hashOf(bytes: []const u8) [64]u8 {
    return core.redact.Redacted([]const u8).init(bytes).digest().hex();
}

/// Writes what is kept under `path`, which it makes when there is none, and
/// then the index of all that is there.
pub fn write(io: std.Io, path: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try std.Io.Dir.cwd().createDirPathOpen(io, path, .{ .open_options = .{ .iterate = true } });
    defer dir.close(io);
    for (kept.items) |k| try replace(io, dir, try arena.print("{s}" ++ extension, .{k.name}), k.bytes);

    const Line = struct {
        name: []const u8,
        blake3: [64]u8,
        fn before(_: void, a: @This(), b: @This()) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    };
    var lines: std.ArrayList(Line) = .empty;
    var walker = try dir.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind == .directory) continue;
        const name = try arena.dupe(u8, std.mem.cutSuffix(u8, entry.path, extension) orelse continue);
        std.mem.replaceScalar(u8, name, std.fs.path.sep, '/');
        const bytes = try entry.dir.readFileAlloc(io, entry.basename, gpa, .unlimited);
        defer gpa.free(bytes);
        try lines.append(arena, .{ .name = name, .blake3 = hashOf(bytes) });
    }
    std.mem.sortUnstable(Line, lines.items, {}, Line.before);
    var index: std.ArrayList(u8) = .empty;
    for (lines.items) |line| try index.print(arena, "{s}\t{s}\n", .{ line.name, line.blake3 });
    try replace(io, dir, index_name, index.items);
}

/// Makes the file `path` of `dir` one of `bytes`, or leaves it as it is.
fn replace(io: std.Io, dir: std.Io.Dir, path: []const u8, bytes: []const u8) !void {
    var file = try dir.createFileAtomic(io, path, .{ .make_path = true, .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.replace(io);
}

// -- What is a credential ---------------------------------------------------

/// The headers that are one, of a request or a response, whatever the SUT
/// says.
const credential_headers = [_][]const u8{ "authorization", "cookie", "set-cookie" };

/// The fields of a request that are one. `access_token` is what a request may
/// have in place of `Authorization` (RFC 6750 §2.2, §2.3).
const credential_fields = [_][]const u8{ "password", "refresh_token", "client_secret", "access_token" };

fn isOneOf(name: []const u8, names: []const []const u8) bool {
    return for (names) |other| {
        if (std.mem.eql(u8, name, other)) break true;
    } else false;
}

fn isCredential(h: Pair) bool {
    return h.secret or for (credential_headers) |name| {
        if (std.ascii.eqlIgnoreCase(h.name, name)) break true;
    } else false;
}

/// What makes `request` one that carries a credential, for a report: no value
/// is in it. Null when it carries none.
fn credentialOf(arena: std.mem.Allocator, request: *const Record) error{OutOfMemory}!?[]const u8 {
    const url = try urlOf(arena, request.field("url") orelse "");
    const body = try bodyOf(arena, request) orelse Text{ .text = request.body };
    for (request.headers) |h| if (isCredential(h)) return try arena.print("the header {s}", .{h.name});
    for ([_]Text{ url, body }, [_][]const u8{ "URL", "body" }) |part, where| for (part.fields) |f| {
        const name = f.name orelse return "the user in its URL";
        if (isOneOf(name, &credential_fields)) return try arena.print("the field {s} of its {s}", .{ name, where });
    };
    for ([_][]const u8{ url.text, body.text, request.field("route") orelse "" }, [_][]const u8{ "URL", "body", "route" }) |text, where| {
        if (redact.nameIn(text)) |name| return try arena.print("the live argument {s} in its {s}", .{ name, where });
    }
    for (request.headers) |h| {
        if (redact.nameIn(h.value)) |name| return try arena.print("the live argument {s} in its header {s}", .{ name, h.name });
    }
    return null;
}

// -- Fields -----------------------------------------------------------------

/// A field of a form or of a URL, or a top-level member of a JSON object.
const Field = struct {
    /// Null of the user in a URL.
    name: ?[]const u8,
    /// Where its value is in the text, and what that is.
    start: usize,
    end: usize,
    value: []const u8,
};

const Text = struct {
    text: []const u8,
    fields: []const Field = &.{},
    /// How it writes a string.
    as: enum { plain, json, url } = .plain,
};

/// The fields from `from` on of `text`, with one of `separators` between two.
fn formFields(arena: std.mem.Allocator, out: *std.ArrayList(Field), text: []const u8, from: usize, separators: []const u8) error{OutOfMemory}!void {
    var start = from;
    while (start < text.len) {
        const end = std.mem.findAnyPos(u8, text, start, separators) orelse text.len;
        if (std.mem.findScalar(u8, text[start..end], '=')) |equals| {
            const value = start + equals + 1;
            try out.append(arena, .{ .name = try decoded(arena, text[start..][0..equals]), .start = value, .end = end, .value = try decoded(arena, text[value..end]) });
        }
        start = end + 1;
    }
}

/// `text` of a form, without its escapes.
fn decoded(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    const own = try arena.dupe(u8, text);
    std.mem.replaceScalar(u8, own, '+', ' ');
    return std.Uri.percentDecodeInPlace(own);
}

/// The members of the object that `text` is as JSON, none of any other JSON;
/// null when it is none.
fn jsonFields(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[]const Field {
    if (!try std.json.validate(arena, text)) return null;
    return readMembers(arena, text) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => unreachable, // it is JSON
    };
}

fn readMembers(arena: std.mem.Allocator, text: []const u8) ![]const Field {
    var out: std.ArrayList(Field) = .empty;
    var scanner: std.json.Scanner = .initCompleteInput(arena, text);
    if (try scanner.next() != .object_begin) return &.{};
    while (true) {
        const name = switch (try scanner.nextAlloc(arena, .alloc_if_needed)) {
            inline .string, .allocated_string => |s| s,
            else => return out.items, // the object's end
        };
        const kind = try scanner.peekNextTokenType();
        const start = scanner.cursor;
        try scanner.skipValue();
        const written = text[start..scanner.cursor];
        try out.append(arena, .{
            .name = name,
            .start = start,
            .end = scanner.cursor,
            // Another is the text it is written as.
            .value = if (kind == .string) try std.json.parseFromSliceLeaky([]const u8, arena, written, .{}) else written,
        });
    }
}

/// The user, the query and the fragment of `url`.
fn urlOf(arena: std.mem.Allocator, url: []const u8) error{OutOfMemory}!Text {
    var out: std.ArrayList(Field) = .empty;
    if (std.mem.find(u8, url, "://")) |scheme| {
        const start = scheme + "://".len;
        const end = std.mem.findAnyPos(u8, url, start, "/?#") orelse url.len;
        if (std.mem.findScalarLast(u8, url[start..end], '@')) |at| try out.append(arena, .{ .name = null, .start = start, .end = start + at, .value = url[start..][0..at] });
    }
    if (std.mem.findAny(u8, url, "?#")) |query| try formFields(arena, &out, url, query + 1, "&#");
    return .{ .text = url, .fields = out.items, .as = .url };
}

/// The body of `r`; null when it is neither JSON nor a form. An empty one is a
/// form without fields. That of a request is a form unless it is JSON,
/// whatever its Content-Type: no credential is missed for want of one.
fn bodyOf(arena: std.mem.Allocator, r: *const Record) error{OutOfMemory}!?Text {
    if (r.header("content-encoding")) |encoding| if (!std.ascii.eqlIgnoreCase(encoding, "identity")) return null;
    if (try jsonFields(arena, r.body)) |fields| return .{ .text = r.body, .fields = fields, .as = .json };
    const content_type = r.header("content-type") orelse "";
    const media_type = content_type[0 .. std.mem.findScalar(u8, content_type, ';') orelse content_type.len];
    const form = std.ascii.eqlIgnoreCase(std.mem.trim(u8, media_type, " \t"), "application/x-www-form-urlencoded");
    if (!form and !r.synchronous() and r.body.len > 0) return null;
    var out: std.ArrayList(Field) = .empty;
    try formFields(arena, &out, r.body, 0, "&");
    return .{ .text = r.body, .fields = out.items, .as = .url };
}

/// The field of a credential that is a part of the multipart body of
/// `request`: `bodyOf` does not read those.
fn inMultipart(arena: std.mem.Allocator, request: *const Record) error{OutOfMemory}!?[]const u8 {
    if (!std.ascii.startsWithIgnoreCase(request.header("content-type") orelse "", "multipart/")) return null;
    for (credential_fields) |name| for ([_][]const u8{ "\"", "" }) |quote| {
        if (std.ascii.findIgnoreCase(request.body, try arena.print("name={s}{s}{s}", .{ quote, name, quote })) != null) return name;
    };
    return null;
}

/// The live value of `r` that is where a file can have no fingerprint: in its
/// method or the name of a header. Null when there is none.
fn inName(arena: std.mem.Allocator, r: *const Record) error{OutOfMemory}!?[]const u8 {
    if (redact.nameIn(r.field("method") orelse "")) |name| return try arena.print("the live argument {s} in its method", .{name});
    for (r.headers) |h| if (redact.nameIn(h.name)) |name| return try arena.print("the live argument {s} in the name of a header", .{name});
    return null;
}

// -- The file of an exchange ------------------------------------------------

/// The bytes of the file of an exchange, or why there is none, which has no
/// value of it.
pub const Result = union(enum) { file: []const u8, refused: []const u8 };

pub fn fileOf(arena: std.mem.Allocator, io: std.Io, wanted: Wanted, request: *const Record, response: *const Record) error{OutOfMemory}!Result {
    if (!request.secrets_told and request.headers.len > 0)
        return .{ .refused = "the SUT does not say which headers of its request are secret, as its kw-http-client is an older one" };
    if (try inMultipart(arena, request)) |field|
        return .{ .refused = try arena.print("its request carries a credential, the field {s} of a multipart body, which nothing can redact", .{field}) };
    for ([_]*const Record{ request, response }, [_][]const u8{ "request", "response" }) |r, what| if (try inName(arena, r)) |where|
        return .{ .refused = try arena.print("its {s} has {s}, which nothing can redact", .{ what, where }) };
    const url = request.field("url") orelse "";
    if (redact.nameIn(url)) |name| {
        const got = redacted(arena, try urlOf(arena, url), &.{}) catch return error.OutOfMemory;
        if (isUrl(url) and !isUrl(got)) return .{ .refused = try arena.print("its request has the live argument {s} in the scheme or the port of its URL, which nothing can redact", .{name}) };
    }
    const credential = try credentialOf(arena, request);
    if (credential) |c| if (wanted.redact == null)
        return .{ .refused = try arena.print("its request carries a credential, {s}, and the `passthrough` has no `:redact`", .{c}) };
    const body = try bodyOf(arena, response);
    if (wanted.redact != null and body == null)
        return .{ .refused = try arena.print("{s}the body of its response is neither JSON nor a form, in which `:redact` finds no field", .{
            if (credential) |c| try arena.print("its request carries a credential, {s}, and ", .{c}) else "",
        }) };
    return .{ .file = encode(arena, io, wanted, request, response, body orelse .{ .text = response.body }) catch return error.OutOfMemory };
}

fn isUrl(text: []const u8) bool {
    return if (std.Uri.parse(text)) |_| true else |_| false;
}

/// Every file has the same id but for the operation, the hash of its name.
fn idOf(name: []const u8) CorrelationID {
    const op = CorrelationID.hash(name);
    return .{
        .timestamp = 0,
        .version = 1,
        .root_op_id = op,
        .user_id = 0,
        .flags = CorrelationID.flag_synthetic,
        .entropy = 0,
        .parent_span_id = 0,
        .current_op_id = op,
        .span_id = 1,
    };
}

fn encode(arena: std.mem.Allocator, io: std.Io, wanted: Wanted, request: *const Record, response: *const Record, response_body: Text) ![]const u8 {
    const named = wanted.redact orelse &.{};
    const of_request = try std.mem.concat(arena, []const u8, &.{ &credential_fields, named });
    const id = idOf(wanted.name);
    var out: std.Io.Writer.Allocating = .init(arena);
    var rec: core.recorder.Recorder(records.HttpClientOps) = try .init(io, arena, &out.writer, records.Driver.http_client.wireName());
    // When it was recorded, after "KWRC" and the version.
    @memset(out.written()[5..][0..8], 0);

    const sent = try redacted(arena, try bodyOf(arena, request) orelse .{ .text = request.body }, of_request);
    try rec.begin(.request, &id.toBytes());
    try rec.str(request.field("method") orelse "");
    try rec.str(try redacted(arena, try urlOf(arena, request.field("url") orelse ""), of_request));
    try writeHeaders(&rec, try captured(arena, request, sent, of_request, id));
    // A `Record` does not tell an empty body from none.
    try rec.strOpt(if (sent.len > 0) sent else null);
    try rec.str(try redacted(arena, .{ .text = request.field("route") orelse "" }, &.{}));
    try rec.end();

    const got = try redacted(arena, response_body, named);
    try rec.begin(.response, &id.toBytes());
    try rec.int(u64, id.span_id);
    try rec.int(u16, response.status);
    try writeHeaders(&rec, try captured(arena, response, got, of_request, id));
    try rec.str(got);
    try rec.end();
    return out.written();
}

/// The headers of `r` as its file has them, whose body there is `body`;
/// `secret` those with a fingerprint for a value.
fn captured(arena: std.mem.Allocator, r: *const Record, body: []const u8, names: []const []const u8, id: CorrelationID) ![]const Pair {
    var out: std.ArrayList(Pair) = .empty;
    for (r.headers) |h| {
        // When the upstream responded, which nothing it says depends on.
        if (std.ascii.eqlIgnoreCase(h.name, "date")) continue;
        const secret = isCredential(h) or redact.nameIn(h.value) != null;
        const value = if (secret)
            try fingerprint(arena, h.value)
        else if (std.ascii.eqlIgnoreCase(h.name, "x-correlation-id"))
            try arena.print("{f}", .{id})
        else if (std.ascii.eqlIgnoreCase(h.name, "content-length") and !std.mem.eql(u8, body, r.body))
            try arena.print("{d}", .{body.len})
        else if (std.ascii.eqlIgnoreCase(h.name, "location") or std.ascii.eqlIgnoreCase(h.name, "referer"))
            try redacted(arena, try urlOf(arena, h.value), names)
        else
            h.value;
        try out.append(arena, .{ .name = h.name, .value = value, .secret = secret });
    }
    return out.items;
}

fn writeHeaders(rec: anytype, headers: []const Pair) !void {
    try rec.int(u32, @intCast(headers.len));
    for (headers) |h| {
        try rec.str(h.name);
        try rec.int(u8, @intFromBool(h.secret));
        try rec.str(h.value);
    }
}

/// KWRC's redacted form of `value`, which kw-http-client's recordings and the
/// KWEV log have too.
fn fingerprint(arena: std.mem.Allocator, value: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try core.redact.serialize(core.redact.Redacted([]const u8).init(value), .{ .whitespace = false }, &out.writer);
    return out.written();
}

/// A string, a key too, or another value of a JSON text, and where it is.
const Node = struct { start: usize, end: usize, string: bool };

/// The strings and the values of `text`, which is JSON, each after those it is
/// in.
fn nodesOf(arena: std.mem.Allocator, text: []const u8) ![]const Node {
    var nodes: std.ArrayList(Node) = .empty;
    var open: std.ArrayList(usize) = .empty;
    var scanner: std.json.Scanner = .initCompleteInput(arena, text);
    while (true) {
        const kind = try scanner.peekNextTokenType();
        const start = scanner.cursor;
        switch (kind) {
            .object_begin, .array_begin => {
                _ = try scanner.next();
                try open.append(arena, nodes.items.len);
                try nodes.append(arena, .{ .start = start, .end = text.len, .string = false });
            },
            .object_end, .array_end => {
                _ = try scanner.next();
                nodes.items[open.pop().?].end = scanner.cursor;
            },
            .end_of_document => return nodes.items,
            else => {
                try scanner.skipValue();
                try nodes.append(arena, .{ .start = start, .end = scanner.cursor, .string = kind == .string });
            },
        }
    }
}

/// How long the escape is that `text` starts with, as JSON or a URL has it; 1
/// when there is none. Two that are one character of JSON are one.
fn escapeLen(as: @FieldType(Text, "as"), text: []const u8) usize {
    return switch (as) {
        .plain => 1,
        .json => if (text[0] != '\\') 1 else if (text.len < 6 or text[1] != 'u') 2 else if (std.ascii.toLower(text[2]) == 'd' and std.mem.findScalar(u8, "89abAB", text[3]) != null) 12 else 6,
        .url => if (text.len >= 3 and text[0] == '%' and std.ascii.isHex(text[1]) and std.ascii.isHex(text[2])) 3 else 1,
    };
}

/// `t` with the values of its fields that `names` has, and every live value, as
/// fingerprints. It is still JSON, a form or a URL: where a live value is a
/// part of an escape the whole escape goes, and of JSON, unless it is inside of
/// a string, the whole value that it is in.
fn redacted(arena: std.mem.Allocator, t: Text, names: []const []const u8) ![]const u8 {
    const Span = struct {
        start: usize,
        end: usize,
        value: []const u8,
        quoted: bool = false,
        fn before(_: void, a: @This(), b: @This()) bool {
            return a.start < b.start or (a.start == b.start and a.end > b.end);
        }
    };
    var spans: std.ArrayList(Span) = .empty;
    for (t.fields) |f| {
        if (f.name) |name| if (!isOneOf(name, names)) continue;
        try spans.append(arena, .{ .start = f.start, .end = f.end, .value = f.value, .quoted = t.as == .json });
    }
    const nodes: []const Node = if (t.as == .json and redact.nameIn(t.text) != null) try nodesOf(arena, t.text) else &.{};
    var pieces: redact.Pieces = .{ .text = t.text };
    var at: usize = 0;
    while (pieces.next()) |piece| : (at = pieces.at) {
        if (piece != .secret) continue;
        var span: Span = .{ .start = at, .end = pieces.at, .value = piece.secret.value };
        var escapes: usize = 0;
        if (t.as == .json) {
            // The last that it is in is the innermost.
            var in: Node = .{ .start = 0, .end = t.text.len, .string = false };
            for (nodes) |node| {
                if (node.start > span.start) break;
                if (node.end >= span.end) in = node;
            }
            escapes = in.start + 1;
            if (!in.string or span.start == in.start or span.end == in.end) {
                span.start = in.start;
                span.end = in.end;
                span.quoted = true;
            }
        }
        if (!span.quoted) while (escapes < span.end) {
            const end = escapes + escapeLen(t.as, t.text[escapes..]);
            if (span.start > escapes and span.start < end) span.start = escapes;
            if (span.end < end) span.end = end;
            escapes = end;
        };
        if (span.start != at or span.end != pieces.at) span.value = t.text[span.start..span.end];
        try spans.append(arena, span);
    }
    std.mem.sortUnstable(Span, spans.items, {}, Span.before);

    var out: std.Io.Writer.Allocating = .init(arena);
    var from: usize = 0;
    var i: usize = 0;
    while (i < spans.items.len) {
        var span = spans.items[i];
        // A live value that is not escaped may go on after its field ends, at
        // an `&` it has: the two are one.
        i += 1;
        while (i < spans.items.len and spans.items[i].start < span.end) : (i += 1) if (spans.items[i].end > span.end) {
            span.end = spans.items[i].end;
            span.value = t.text[span.start..span.end];
        };
        try out.writer.writeAll(t.text[from..span.start]);
        if (span.quoted) try out.writer.writeByte('"');
        try writeAs(&out.writer, t, try fingerprint(arena, span.value));
        if (span.quoted) try out.writer.writeByte('"');
        from = span.end;
    }
    try out.writer.writeAll(t.text[from..]);
    return out.written();
}

/// `string` as `t` writes what is in a string.
fn writeAs(w: *std.Io.Writer, t: Text, string: []const u8) !void {
    switch (t.as) {
        .plain => try w.writeAll(string),
        .json => try std.json.Stringify.encodeJsonStringChars(string, .{}, w),
        .url => for (string) |c| {
            if (std.ascii.isAlphanumeric(c) or c == '.') try w.writeByte(c) else try w.print("%{X:0>2}", .{c});
        },
    }
}

// ---------------------------------------------------------------------------

const testing = std.testing;

/// Of a test.
pub fn isKept(name: []const u8) bool {
    return for (kept.items) |k| {
        if (std.mem.eql(u8, k.name, name)) break true;
    } else false;
}

/// Of a test, at its end.
pub fn forget() void {
    for (kept.items) |k| {
        gpa.free(k.name);
        gpa.free(k.bytes);
    }
    kept.clearAndFree(gpa);
    asked = false;
}

/// An exchange of a test, a POST unless it has no body.
const Exchange = struct {
    url: []const u8 = "http://idp.test/token",
    headers: []const Pair = &.{},
    body: []const u8 = "",
    response_headers: []const Pair = &.{},
    response: []const u8 = "{}",
    redact: ?[]const []const u8 = null,
    method: ?[]const u8 = null,
    route: []const u8 = "token",

    fn result(e: Exchange, arena: std.mem.Allocator) !Result {
        const fields = [_]Pair{ .{ .name = "method", .value = e.method orelse if (e.body.len > 0) "POST" else "GET" }, .{ .name = "url", .value = e.url }, .{ .name = "route", .value = e.route } };
        const request: Record = .{ .channel = "idp", .driver = .http_client, .op = "request", .correlation = null, .fields = &fields, .headers = e.headers, .secrets_told = true, .body = e.body };
        const response: Record = .{ .channel = "", .driver = .http, .op = "response", .correlation = null, .headers = e.response_headers, .status = 200, .body = e.response };
        return fileOf(arena, testing.io, .{ .name = "idp/token", .redact = e.redact }, &request, &response);
    }

    /// Its file, read with core's reader; that it is refused is an error.
    fn file(e: Exchange, arena: std.mem.Allocator) !File {
        return switch (try e.result(arena)) {
            .file => |bytes| .read(arena, bytes),
            .refused => |why| {
                std.debug.print("refused: {s}\n", .{why});
                return error.TestUnexpectedResult;
            },
        };
    }

    fn expectRefused(e: Exchange, arena: std.mem.Allocator, why: []const u8) !void {
        switch (try e.result(arena)) {
            .file => return error.TestUnexpectedResult,
            .refused => |got| try testing.expectEqualStrings(why, got),
        }
    }
};

/// What a file has, of the names `Exchange` has them by.
const File = struct {
    bytes: []const u8,
    method: []const u8,
    url: []const u8,
    headers: []const Pair,
    body: ?[]const u8,
    route: []const u8,
    status: u16,
    response_headers: []const Pair,
    response: []const u8,

    fn read(arena: std.mem.Allocator, bytes: []const u8) !File {
        var r: core.reader.Reader(records.HttpClientOps) = .{ .buffer = bytes, .allocator = arena };
        const header = try r.header();
        try testing.expectEqual(4, header.version);
        try testing.expectEqualStrings("http-client", header.driver);
        try testing.expectEqual(0, header.timestamp);
        const request = (try r.next()).?;
        try testing.expectEqual(.request, request.op);
        var f: File = undefined;
        f.bytes = bytes;
        f.method = try r.str();
        f.url = try r.str();
        f.headers = try readHeaders(arena, &r);
        f.body = try r.strOpt();
        f.route = try r.str();
        const response = (try r.next()).?;
        try testing.expectEqual(.response, response.op);
        try testing.expectEqualSlices(u8, request.correlation, response.correlation);
        try testing.expectEqual(records.correlationOf(request.correlation).?.span_id, try r.int(u64));
        f.status = try r.int(u16);
        f.response_headers = try readHeaders(arena, &r);
        f.response = try r.str();
        try testing.expectEqual(null, try r.next());
        return f;
    }

    fn readHeaders(arena: std.mem.Allocator, r: anytype) ![]const Pair {
        const out = try arena.alloc(Pair, try r.int(u32));
        for (out) |*h| {
            h.name = try r.str();
            h.secret = try r.int(u8) == 1;
            h.value = try r.str();
        }
        return out;
    }
};

fn expectNone(bytes: []const u8, value: []const u8) !void {
    if (std.mem.find(u8, bytes, value) == null) return;
    std.debug.print("\"{s}\" is in {f}\n", .{ value, std.ascii.hexEscape(bytes, .lower) });
    return error.TestUnexpectedResult;
}

const form_type: Pair = .{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" };
const json_type: Pair = .{ .name = "content-type", .value = "application/json; charset=utf-8" };

test "an exchange without a credential is captured as it is, and the same in every run" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const document = "{ \"issuer\": \"https://idp.test\",\n  \"password\": [1.50, null] }\n";
    var bytes: [2][]const u8 = undefined;
    for (&bytes, [_][]const u8{ "one", "two" }) |*b, run| {
        const f = try (Exchange{
            .url = "http://idp.test/.well-known/openid-configuration?a=b%20c",
            // The value of a field is no name of one.
            .headers = &.{ .{ .name = "accept", .value = "refresh_token=x" }, .{ .name = "X-Correlation-Id", .value = run } },
            .response = document,
            .response_headers = &.{ json_type, .{ .name = "Date", .value = run }, .{ .name = "Content-Length", .value = "61" } },
        }).file(arena);
        try testing.expectEqualStrings("GET", f.method);
        try testing.expectEqualStrings("token", f.route);
        try testing.expectEqualStrings("http://idp.test/.well-known/openid-configuration?a=b%20c", f.url);
        try testing.expectEqualDeep(@as([]const Pair, &.{
            .{ .name = "accept", .value = "refresh_token=x" },
            .{ .name = "X-Correlation-Id", .value = try arena.print("{f}", .{idOf("idp/token")}) },
        }), f.headers);
        try testing.expectEqual(null, f.body);
        try testing.expectEqual(200, f.status);
        try testing.expectEqualStrings(document, f.response);
        try testing.expectEqualDeep(@as([]const Pair, &.{ json_type, .{ .name = "Content-Length", .value = "61" } }), f.response_headers);
        b.* = f.bytes;
    }
    try testing.expectEqualSlices(u8, bytes[0], bytes[1]);
    // With another body it needs no `:redact` either.
    for ([_][]const u8{ "<html>", "", "\x1f\x8b\x00" }) |body| {
        try testing.expectEqualStrings(body, (try (Exchange{ .response = body }).file(arena)).response);
    }
}

test "each credential of a request is in no file, and wants a `:redact`" {
    defer redact.forget();
    try redact.add("rt", "l1ve \"v&lue\"/");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]struct { Exchange, []const u8 }{
        .{ .{ .headers = &.{ .{ .name = "x-a", .value = "1" }, .{ .name = "X-Api-Key", .value = "hunter2", .secret = true } } }, "the header X-Api-Key" },
        .{ .{ .headers = &.{.{ .name = "AUTHORIZATION", .value = "Bearer hunter2" }} }, "the header AUTHORIZATION" },
        .{ .{ .headers = &.{.{ .name = "Cookie", .value = "s=hunter2" }} }, "the header Cookie" },
        .{ .{ .headers = &.{form_type}, .body = "username=ann&password=hunter2" }, "the field password of its body" },
        .{ .{ .headers = &.{form_type}, .body = "refresh_token=hunter2&grant_type=refresh_token" }, "the field refresh_token of its body" },
        .{ .{ .headers = &.{form_type}, .body = "client_secret=hunter2" }, "the field client_secret of its body" },
        // Whatever its type, and however the name is written.
        .{ .{ .body = "a=1&refresh%5Ftoken=hunter2" }, "the field refresh_token of its body" },
        .{ .{ .headers = &.{json_type}, .body = "{\"a\":{\"b\":[1]},\"pass\\u0077ord\":\"hunter2\"}" }, "the field password of its body" },
        .{ .{ .url = "http://idp.test/x?a=1&client_secret=hunter2#top" }, "the field client_secret of its URL" },
        .{ .{ .url = "http://idp.test/x#password=hunter2" }, "the field password of its URL" },
        .{ .{ .url = "http://idp.test/me?access_token=hunter2" }, "the field access_token of its URL" },
        .{ .{ .url = "http://ann:hunter2@idp.test/x@y" }, "the user in its URL" },
        // A live value, however it is written there.
        .{ .{ .url = "http://idp.test/x?q=l1ve%20%22v%26lue%22%2F" }, "the live argument rt in its URL" },
        .{ .{ .url = "http://idp.test/l1ve+%22v&lue%22/" }, "the live argument rt in its URL" },
        .{ .{ .headers = &.{.{ .name = "x-token", .value = "is l1ve \"v&lue\"/" }} }, "the live argument rt in its header x-token" },
        .{ .{ .headers = &.{form_type}, .body = "code=l1ve+%22v%26lue%22%2F" }, "the live argument rt in its body" },
        // Its `&` ends the field, and not the value.
        .{ .{ .headers = &.{form_type}, .body = "refresh_token=l1ve \"v&lue\"/&a=1" }, "the field refresh_token of its body" },
        .{ .{ .url = "http://idp.test/x?password=l1ve+%22v&lue%22/#a" }, "the field password of its URL" },
        .{ .{ .headers = &.{json_type}, .body = "{\"a\":[\"x l1ve \\\"v&lue\\\"\\/\"]}" }, "the live argument rt in its body" },
        .{ .{ .route = "l1ve \"v&lue\"/" }, "the live argument rt in its route" },
        .{ .{ .headers = &.{.{ .name = "content-type", .value = "text/plain" }}, .body = "l1ve \"v&lue\"/" }, "the live argument rt in its body" },
    }) |case| {
        const without, const what = case;
        errdefer std.debug.print("of {s}: {s} {s}\n", .{ what, without.url, without.body });
        try without.expectRefused(arena, try arena.print("its request carries a credential, {s}, and the `passthrough` has no `:redact`", .{what}));
        var with = without;
        with.redact = &.{};
        const f = try with.file(arena);
        try expectNone(f.bytes, "hunter2");
        try expectNone(f.bytes, "l1ve");
        try expectNone(f.bytes, "lue");
        try testing.expectEqual(without.headers.len, f.headers.len);
        // What is no credential is there as it was.
        for (without.headers, f.headers) |h, got| try testing.expectEqual(got.secret, !std.mem.eql(u8, h.value, got.value));
        _ = try std.Uri.parse(f.url);
        if (without.headers.len > 0 and std.mem.eql(u8, without.headers[0].value, json_type.value)) try testing.expect(try std.json.validate(arena, f.body.?));
    }
}

test "the tokens of a response that `:redact` names are fingerprints, and the rest is as it came" {
    defer redact.forget();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request: Exchange = .{ .headers = &.{form_type}, .body = "grant_type=refresh_token&refresh_token=r%2F1&code=c1" };
    for ([_]struct { headers: []const Pair = &.{json_type}, form: bool = false, response: []const u8, redact: []const []const u8, wanted: []const u8 }{
        .{
            .response = "{\"access_token\": \"a\\/1\",\"token_type\":\"Bearer\",\n\"expires_in\" : 300, \"refresh_token\":\"r/1\"}",
            .redact = &.{ "access_token", "refresh_token" },
            .wanted = "{\"access_token\": \"<a/1>\",\"token_type\":\"Bearer\",\n\"expires_in\" : 300, \"refresh_token\":\"<r/1>\"}",
        },
        // One that is written another way, twice, or is no string.
        .{ .response = "{\"\\u0061\":1, \"a\":{\"b\":[\"}\"]} ,\"a\" : null,\"b\":2}", .redact = &.{"a"}, .wanted = "{\"\\u0061\":\"<1>\", \"a\":\"<{\"b\":[\"}\"]}>\" ,\"a\" : \"<null>\",\"b\":2}" },
        // Only a member of the top, and nothing for one that is not there.
        .{ .response = "{\"data\":{\"a\":1}}", .redact = &.{"a"}, .wanted = "{\"data\":{\"a\":1}}" },
        .{ .response = "[{\"a\":1}]", .redact = &.{"a"}, .wanted = "[{\"a\":1}]" },
        .{ .response = "{\"access_token\":\"a1\"}", .redact = &.{}, .wanted = "{\"access_token\":\"a1\"}" },
        .{ .headers = &.{.{ .name = "content-type", .value = "Application/X-WWW-Form-Urlencoded ; charset=utf-8" }}, .form = true, .response = "a=1", .redact = &.{"a"}, .wanted = "a=<1>" },
        .{ .headers = &.{form_type}, .form = true, .response = "access_token=a%2F1&scope=&token%5Ftype=b", .redact = &.{ "access_token", "token_type" }, .wanted = "access_token=<a/1>&scope=&token%5Ftype=<b>" },
        // There is nothing in it.
        .{ .headers = &.{}, .response = "", .redact = &.{"a"}, .wanted = "" },
    }) |case| {
        var e = request;
        e.response_headers = case.headers;
        e.response = case.response;
        e.redact = case.redact;
        const f = try e.file(arena);
        try testing.expectEqualStrings(try expanded(arena, .{ .text = "", .as = if (case.form) .url else .json }, case.wanted), f.response);
        try expectNone(f.body.?, "r%2F1");
        try expectNone(f.body.?, "r/1");
        try testing.expect(std.mem.startsWith(u8, f.body.?, "grant_type=refresh_token&refresh_token=.") and std.mem.endsWith(u8, f.body.?, "&code=c1"));
    }
    // In KWRC's form, and what the request has of a FIELD is one too.
    var e = request;
    e.redact = &.{"code"};
    const body = (try e.file(arena)).body.?;
    const decoded_body = try decoded(arena, body);
    try testing.expect(std.mem.endsWith(u8, decoded_body, try arena.print("&code=.{{.len=2,.blake3=\"{s}\"}}", .{core.redact.Redacted([]const u8).init("c1").digest().hex()})));
}

test "of a response too, a header that is a credential is a fingerprint, and one with a URL has none in it" {
    defer redact.forget();
    try redact.add("rt", "l1ve/value");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const f = try (Exchange{
        .headers = &.{.{ .name = "Referer", .value = "http://app.test/?password=hunter2&a=1" }},
        .response = "{\"code\":\"hunter2\",\"seen\":\"l1ve\\/value\"}",
        .response_headers = &.{
            .{ .name = "set-cookie", .value = "a=hunter2" },
            .{ .name = "Set-Cookie", .value = "b=2" },
            .{ .name = "Location", .value = "http://app.test/cb?state=s&code=hunter2#refresh_token=hunter2" },
            .{ .name = "x-seen", .value = "l1ve/value" },
            .{ .name = "content-length", .value = "39" },
        },
        .redact = &.{"code"},
    }).file(arena);
    try expectNone(f.bytes, "hunter2");
    try expectNone(f.bytes, "l1ve");
    const headers = f.response_headers;
    for (headers, [_]bool{ true, true, false, true, false }) |h, secret| try testing.expectEqual(secret, h.secret);
    try testing.expectEqualStrings(try fingerprint(arena, "b=2"), headers[1].value);
    try testing.expect(std.mem.startsWith(u8, headers[2].value, "http://app.test/cb?state=s&code=.") and std.mem.find(u8, headers[2].value, "#refresh_token=.") != null);
    // It is as long as the body that is there.
    try testing.expectEqual(f.response.len, try std.fmt.parseInt(usize, headers[4].value, 10));
    const body = try std.json.parseFromSliceLeaky(struct { code: []const u8, seen: []const u8 }, arena, f.response, .{});
    try testing.expectEqualStrings(try fingerprint(arena, "l1ve/value"), body.seen);
    try testing.expectEqualStrings(try fingerprint(arena, "hunter2"), body.code);
}

test "a live value is a fingerprint wherever JSON, a form or a URL has it, and these stay what they are" {
    defer redact.forget();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // `<TEXT>` is the fingerprint of TEXT.
    for ([_]struct { live: []const u8, as: @FieldType(Text, "as") = .json, text: []const u8, wanted: []const u8 }{
        .{ .live = "4711", .text = "{\"pin\": 4711 ,\"n\":[1.50,null], \"s\":\"is 4711.\"}", .wanted = "{\"pin\": \"<4711>\" ,\"n\":[1.50,null], \"s\":\"is <4711>.\"}" },
        // A part of a number, of another value, or of a key.
        .{ .live = "4711", .text = "{\"a\":[1,-14711.5e3],\"b\":2}", .wanted = "{\"a\":[1,\"<-14711.5e3>\"],\"b\":2}" },
        .{ .live = "ru", .text = "[true,\"true\",false]", .wanted = "[\"<true>\",\"t<ru>e\",false]" },
        .{ .live = "4711", .text = "{\"x4711\":{\"4711\":4711}}", .wanted = "{\"x<4711>\":{\"<4711>\":\"<4711>\"}}" },
        .{ .live = "4711", .text = " 4711\n", .wanted = " \"<4711>\"\n" },
        // JSON itself, or with a part of what is around it.
        .{ .live = "{\"k\":[1]}", .text = "{\"a\":{\"k\":[1]},\"b\":2}", .wanted = "{\"a\":\"<{\"k\":[1]}>\",\"b\":2}" },
        .{ .live = "\"k\"", .text = "[\"k\",\"\\\"k\\\"\"]", .wanted = "[\"<\"k\">\",\"<\"k\">\"]" },
        .{ .live = "k\"", .text = "[\"ok\",1]", .wanted = "[\"<\"ok\">\",1]" },
        .{ .live = "1,2", .text = "{\"a\":[1,2],\"b\":2}", .wanted = "{\"a\":\"<[1,2]>\",\"b\":2}" },
        .{ .live = "4711\n", .text = "4711\n", .wanted = "\"<4711\n>\"" },
        // A part of an escape.
        .{ .live = "nb", .text = "[\"a\\nb\\\\nb\"]", .wanted = "[\"a<\\nb>\\\\<nb>\"]" },
        .{ .live = "0022", .text = "[\"a\\u0022b\"]", .wanted = "[\"a<\\u0022>b\"]" },
        .{ .live = "de00", .text = "[\"a\\ud83d\\ude00b\"]", .wanted = "[\"a<\\ud83d\\ude00>b\"]" },
        .{ .live = "2F", .as = .url, .text = "a=1%2F&b=2F&c=%252F", .wanted = "a=1<%2F>&b=<2F>&c=%25<2F>" },
        .{ .live = "x%", .as = .url, .text = "a=x%41&b=x%&c=1", .wanted = "a=<x%41>&b=<x%>&c=1" },
    }) |case| {
        errdefer std.debug.print("of {s} in {s}\n", .{ case.live, case.text });
        redact.forget();
        try redact.add("rt", case.live);
        const t: Text = .{ .text = case.text, .as = case.as };
        const got = try redacted(arena, t, &.{});
        try testing.expectEqualStrings(try expanded(arena, t, case.wanted), got);
        if (case.as != .json) continue;
        try testing.expect(try std.json.validate(arena, got));
        // The same in a file, of either side.
        const f = try (Exchange{ .headers = &.{json_type}, .body = case.text, .response_headers = &.{json_type}, .response = case.text, .redact = &.{} }).file(arena);
        try testing.expectEqualStrings(got, f.body.?);
        try testing.expectEqualStrings(got, f.response);
    }
    // With a FIELD that has it, and one that has not.
    redact.forget();
    try redact.add("rt", "4711");
    const text = "{\"a\":[4711],\"b\":4711,\"c\":1}";
    const got = try redacted(arena, .{ .text = text, .as = .json, .fields = (try jsonFields(arena, text)).? }, &.{ "a", "c" });
    try testing.expectEqualStrings(try expanded(arena, .{ .text = "", .as = .json }, "{\"a\":\"<[4711]>\",\"b\":\"<4711>\",\"c\":\"<1>\"}"), got);
}

/// `wanted` with the fingerprint of TEXT, as `t` writes it, for each `<TEXT>`.
fn expanded(arena: std.mem.Allocator, t: Text, wanted: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var rest = wanted;
    while (std.mem.findScalar(u8, rest, '<')) |start| {
        const end = std.mem.findScalar(u8, rest, '>').?;
        try out.writer.writeAll(rest[0..start]);
        try writeAs(&out.writer, t, try fingerprint(arena, rest[start + 1 .. end]));
        rest = rest[end + 1 ..];
    }
    try out.writer.writeAll(rest);
    return out.written();
}

test "an exchange with a live value where no fingerprint can be is refused, with a `:redact` too" {
    defer redact.forget();
    try redact.add("pin", "4711");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]?[]const []const u8{ null, &.{} }) |fields| {
        for ([_]struct { Exchange, []const u8 }{
            .{ .{ .headers = &.{.{ .name = "x-4711-a", .value = "1" }} }, "its request has the live argument pin in the name of a header" },
            .{ .{ .headers = &.{.{ .name = "4711", .value = "1", .secret = true }} }, "its request has the live argument pin in the name of a header" },
            .{ .{ .response_headers = &.{ json_type, .{ .name = "x-4711", .value = "1" } } }, "its response has the live argument pin in the name of a header" },
            .{ .{ .method = "GET4711" }, "its request has the live argument pin in its method" },
            .{ .{ .url = "http://idp.test:4711/token" }, "its request has the live argument pin in the scheme or the port of its URL" },
            .{ .{ .url = "http4711://idp.test/token" }, "its request has the live argument pin in the scheme or the port of its URL" },
        }) |case| {
            var e = case[0];
            e.redact = fields;
            try e.expectRefused(arena, try arena.print("{s}, which nothing can redact", .{case[1]}));
        }
    }
    // Its host can have one.
    const f = try (Exchange{ .url = "http://a4711.test/", .redact = &.{} }).file(arena);
    try expectNone(f.url, "4711");
    _ = try std.Uri.parse(f.url);
}

test "what nothing can redact is refused" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const neither = "the body of its response is neither JSON nor a form, in which `:redact` finds no field";
    for ([_]Exchange{
        .{ .response = "<html>hunter2</html>" },
        .{ .response = "access_token=hunter2" }, // of no type
        // Of one that only starts as a form's does.
        .{ .response = "access_token=hunter2", .response_headers = &.{.{ .name = "content-type", .value = "application/x-www-form-urlencoded-v2" }} },
        .{ .response = "access_token=hunter2", .response_headers = &.{.{ .name = "content-type", .value = "application/x-www-form-urlencoded+x; charset=utf-8" }} },
        .{ .response = "{\"access_token\":\"hunter2\"" },
        .{ .response = "{\"access_token\":\"hunter2\"}{}" },
        .{ .response = "access_token=hunter2", .response_headers = &.{ form_type, .{ .name = "content-encoding", .value = "gzip" } } },
    }) |case| {
        var e = case;
        e.redact = &.{};
        try e.expectRefused(arena, neither);
        e.headers = &.{.{ .name = "authorization", .value = "hunter2" }};
        try e.expectRefused(arena, "its request carries a credential, the header authorization, and " ++ neither);
    }
    for ([_][]const u8{ "name=\"password\"", "name=password" }) |part| {
        try (Exchange{
            .headers = &.{.{ .name = "content-type", .value = "multipart/form-data; boundary=b" }},
            .body = try arena.print("--b\r\nContent-Disposition: form-data; {s}\r\n\r\nhunter2\r\n--b--", .{part}),
            .redact = &.{},
        }).expectRefused(arena, "its request carries a credential, the field password of a multipart body, which nothing can redact");
    }
    // An older SUT, whose headers may be secret.
    const request: Record = .{ .channel = "idp", .driver = .http_client, .op = "request", .correlation = null, .headers = &.{.{ .name = "a", .value = "hunter2" }} };
    const got = try fileOf(arena, testing.io, .{ .name = "x", .redact = &.{} }, &request, &request);
    try testing.expectEqualStrings("the SUT does not say which headers of its request are secret, as its kw-http-client is an older one", got.refused);
}

test "the files are written by their names, and the index has a line for each that is there, sorted" {
    defer forget();
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try arena.print(".zig-cache/tmp/{s}/new/fixtures", .{&tmp.sub_path});
    try write(io, path);
    try testing.expectEqualStrings("", try tmp.dir.readFileAlloc(io, "new/fixtures/kwspec.fixtures", arena, .unlimited));

    // One of an earlier run, and what is none.
    try tmp.dir.writeFile(io, .{ .sub_path = "new/fixtures/a-b.kwrc", .data = "old" });
    try tmp.dir.writeFile(io, .{ .sub_path = "new/fixtures/a.kwrc.bak", .data = "x" });
    try keep("b/c/d", "first");
    try keep("a", "2");
    try keep("a/b", "3");
    try keep("b/c/d", "1");
    var wanted: std.ArrayList(u8) = .empty;
    for ([_][]const u8{ "a", "a-b", "a/b", "b/c/d" }, [_][]const u8{ "2", "old", "3", "1" }) |name, bytes|
        try wanted.print(arena, "{s}\t{s}\n", .{ name, core.redact.Redacted([]const u8).init(bytes).digest().hex() });
    for (0..2) |_| {
        try write(io, path);
        try testing.expectEqualStrings(wanted.items, try tmp.dir.readFileAlloc(io, "new/fixtures/kwspec.fixtures", arena, .unlimited));
        try testing.expectEqualStrings("1", try tmp.dir.readFileAlloc(io, "new/fixtures/b/c/d.kwrc", arena, .unlimited));
    }
    // Where a directory cannot be made.
    try testing.expect(std.meta.isError(write(io, try arena.print("{s}/a.kwrc", .{path}))));
}
