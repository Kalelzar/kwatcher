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

//! Bodies, codecs, and streaming — the egress mirror of the ingress
//! result-type family: typed envelopes that own their content type and their
//! (de)serialization.
//!
//! The codec contract (duck-typed, mirrors the ingress formatter shape minus
//! the `*http.Response` parameter, plus `read`):
//!
//! ```zig
//! pub const ContentType: []const u8;
//! pub const Value: type;
//! value: Value,
//! pub fn write(self: *const @This(), writer: *std.Io.Writer) !void;   // request side
//! pub fn read(reader: *std.Io.Reader, allocator: std.mem.Allocator) !@This(); // response side
//! ```
//!
//! One type serves both directions; a codec implementing only one of
//! `write`/`read` is usable only on that side (compile-checked at the use
//! site). Sugar: a *plain* type `T` anywhere a body type is expected means
//! `Json(T)` and the handler/scheduler sees `T` itself; `[]const u8` means
//! raw bytes with any content type; `*std.Io.Reader` / `StreamBody` are
//! streams (driver-handled, never decoded here).

const std = @import("std");
const core = @import("kw-core");

const request = @import("request.zig");
pub const Header = request.Header;
pub const StreamBody = request.StreamBody;

// ---------------------------------------------------------------------------
// Contract checks
// ---------------------------------------------------------------------------

pub fn isCodec(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and
        @hasDecl(T, "ContentType") and
        @hasDecl(T, "Value") and
        @hasField(T, "value");
}

pub fn codecCanWrite(comptime T: type) bool {
    return isCodec(T) and @hasDecl(T, "write");
}

pub fn codecCanRead(comptime T: type) bool {
    return isCodec(T) and @hasDecl(T, "read");
}

fn isOneOf(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "__kw_one_of");
}

/// How a declared body type is handled, per side.
pub const BodyKind = enum {
    /// A codec envelope: the declared type owns (de)serialization.
    codec,
    /// `OneOf(...)`: the response Content-Type selects the decoder.
    one_of,
    /// `[]const u8`: verbatim bytes, any content type.
    raw_any,
    /// `*std.Io.Reader` / `StreamBody`: the driver streams; never decoded.
    stream,
    /// Any other type: sugar for `Json(T)`, the user sees `T` itself.
    plain_json,
};

pub fn classify(comptime T: type) BodyKind {
    if (T == []const u8) return .raw_any;
    if (T == *std.Io.Reader) return .stream;
    if (T == StreamBody) return .stream;
    if (comptime isOneOf(T)) return .one_of;
    if (comptime isCodec(T)) return .codec;
    return .plain_json;
}

// ---------------------------------------------------------------------------
// Built-in codecs
// ---------------------------------------------------------------------------

/// `application/json`, encoded via `std.json.fmt`, decoded with the
/// strict-then-lenient convention (`core.json.parseLenient`).
pub fn Json(comptime T: type) type {
    return struct {
        pub const ContentType: []const u8 = "application/json";
        pub const Value = T;
        value: Value,

        pub fn write(self: *const @This(), writer: *std.Io.Writer) !void {
            try std.json.fmt(self.value, .{}).format(writer);
        }

        pub fn read(reader: *std.Io.Reader, allocator: std.mem.Allocator) !@This() {
            const bytes = try reader.allocRemaining(allocator, .unlimited);
            return .{ .value = try core.json.parseLenient(T, allocator, bytes) };
        }
    };
}

/// Verbatim bytes with the declared content type, both directions.
pub fn Raw(comptime content_type: []const u8) type {
    return struct {
        pub const ContentType: []const u8 = content_type;
        pub const Value = []const u8;
        value: Value,

        pub fn write(self: *const @This(), writer: *std.Io.Writer) !void {
            try writer.writeAll(self.value);
        }

        pub fn read(reader: *std.Io.Reader, allocator: std.mem.Allocator) !@This() {
            return .{ .value = try reader.allocRemaining(allocator, .unlimited) };
        }
    };
}

// ---------------------------------------------------------------------------
// OneOf — content-type driven decode dispatch
// ---------------------------------------------------------------------------

/// Strip `;charset=...`-style parameters and surrounding whitespace from a
/// Content-Type header value.
pub fn baseContentType(ct: []const u8) []const u8 {
    const end = std.mem.findScalar(u8, ct, ';') orelse ct.len;
    return std.mem.trim(u8, ct[0..end], " \t");
}

/// The upstream may send one of these; the response's Content-Type selects
/// the decoder. `value` is a tagged union keyed by the codecs' ContentType
/// strings; the handler switches on what actually arrived. Members must be
/// read-capable codecs (streams are not allowed — decode dispatch needs the
/// body intact); duplicate content types are a compile error.
pub fn OneOf(comptime codecs: []const type) type {
    comptime {
        if (codecs.len == 0) @compileError("OneOf needs at least one codec member.");
        for (codecs, 0..) |C, i| {
            if (C == StreamBody or C == *std.Io.Reader)
                @compileError("OneOf members must be codecs; streaming members are not allowed (decode dispatch needs the body intact).");
            if (!isCodec(C))
                @compileError("OneOf member '" ++ @typeName(C) ++ "' is not a codec (needs ContentType/Value/value).");
            if (!codecCanRead(C))
                @compileError("OneOf member '" ++ @typeName(C) ++ "' implements no `read`; it cannot appear on the response side.");
            for (codecs[0..i]) |P| {
                if (std.mem.eql(u8, P.ContentType, C.ContentType))
                    @compileError("Duplicate content type '" ++ C.ContentType ++ "' in OneOf ('" ++
                        @typeName(P) ++ "' and '" ++ @typeName(C) ++ "').");
            }
        }
    }

    const TagEnum = blk: {
        const Tag = std.math.IntFittingRange(0, codecs.len - 1);
        var names: [codecs.len][:0]const u8 = undefined;
        var values: [codecs.len]Tag = undefined;
        for (codecs, 0..) |C, i| {
            names[i] = C.ContentType ++ "\x00";
            values[i] = i;
        }
        const field_names = names;
        const field_values = values;
        break :blk @Enum(Tag, .exhaustive, &field_names, &field_values);
    };

    const Union = blk: {
        var names: [codecs.len][:0]const u8 = undefined;
        var types: [codecs.len]type = undefined;
        for (codecs, 0..) |C, i| {
            names[i] = C.ContentType ++ "\x00";
            types[i] = C.Value;
        }
        const field_names = names;
        const field_types = types;
        const attrs: [codecs.len]std.lang.Type.Union.FieldAttributes = @splat(.{});
        break :blk @Union(.auto, TagEnum, &field_names, &field_types, &attrs);
    };

    return struct {
        pub const __kw_one_of = {};
        pub const Codecs = codecs;
        pub const Tags = TagEnum;
        pub const Value = Union;
        value: Value,

        pub fn decode(
            content_type: ?[]const u8,
            reader: *std.Io.Reader,
            allocator: std.mem.Allocator,
        ) !@This() {
            const ct = baseContentType(content_type orelse return error.UnexpectedContentType);
            inline for (codecs) |C| {
                if (std.mem.eql(u8, ct, C.ContentType)) {
                    const c = try C.read(reader, allocator);
                    return .{ .value = @unionInit(Value, C.ContentType, c.value) };
                }
            }
            return error.UnexpectedContentType;
        }
    };
}

// ---------------------------------------------------------------------------
// Response headers
// ---------------------------------------------------------------------------

/// A view over response headers. The slice must be arena-copied at exchange
/// time: the std response head lives in connection buffers that are reused
/// when the connection returns to the keep-alive pool.
pub const HeaderView = struct {
    headers: []const Header,

    /// Case-insensitive name lookup (header names are, per RFC 9110).
    pub fn get(self: HeaderView, name: []const u8) ?[]const u8 {
        for (self.headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        }
        return null;
    }

    pub fn iterator(self: HeaderView) Iterator {
        return .{ .headers = self.headers };
    }

    pub const Iterator = struct {
        headers: []const Header,
        i: usize = 0,

        pub fn next(self: *Iterator) ?Header {
            if (self.i >= self.headers.len) return null;
            defer self.i += 1;
            return self.headers[self.i];
        }
    };
};

// ---------------------------------------------------------------------------
// Accept derivation
// ---------------------------------------------------------------------------

/// Derive the Accept header from the body types declared across a route's
/// response handlers: codec -> its ContentType, OneOf -> all member content
/// types, plain type -> application/json, raw/stream -> */*. Declaration
/// order preserved, duplicates dropped. An explicit Accept (default headers
/// or a Request override) wins outright — callers check that first.
pub fn deriveAccept(comptime body_types: []const type) []const u8 {
    comptime {
        var types: []const []const u8 = &.{};
        for (body_types) |BT| {
            const cts: []const []const u8 = switch (classify(BT)) {
                .codec => &.{BT.ContentType},
                .one_of => blk: {
                    var m: []const []const u8 = &.{};
                    for (BT.Codecs) |C| m = m ++ .{C.ContentType};
                    break :blk m;
                },
                .plain_json => &.{"application/json"},
                .raw_any, .stream => &.{"*/*"},
            };
            for (cts) |ct| {
                for (types) |seen| {
                    if (std.mem.eql(u8, seen, ct)) break;
                } else types = types ++ .{ct};
            }
        }
        if (types.len == 0) return "*/*";
        var out: []const u8 = types[0];
        for (types[1..]) |ct| out = out ++ ", " ++ ct;
        return out;
    }
}

// ---------------------------------------------------------------------------
// Decode/encode entry points (used by the driver engine)
// ---------------------------------------------------------------------------

/// Decode a response body into the handler's declared type. Streams never
/// come through here — the driver hands the raw reader to the handler.
pub fn decodeAs(
    comptime BT: type,
    reader: *std.Io.Reader,
    allocator: std.mem.Allocator,
    content_type: ?[]const u8,
) !BT {
    return switch (comptime classify(BT)) {
        .codec => blk: {
            if (comptime !codecCanRead(BT))
                @compileError("Codec '" ++ @typeName(BT) ++ "' implements no `read`; it cannot be a response body.");
            break :blk try BT.read(reader, allocator);
        },
        .one_of => try BT.decode(content_type, reader, allocator),
        .raw_any => try reader.allocRemaining(allocator, .unlimited),
        .plain_json => (try Json(BT).read(reader, allocator)).value,
        .stream => @compileError("Streaming bodies are driver-handled; decodeAs must not see them."),
    };
}

/// The wire content type for a request body type, or null when it is only
/// known at runtime (streams carry their own).
pub fn requestContentType(comptime BT: type) ?[]const u8 {
    return switch (comptime classify(BT)) {
        .codec => BT.ContentType,
        .plain_json => "application/json",
        .raw_any => "application/octet-stream",
        .stream => null,
        .one_of => @compileError("OneOf is a response-side construct; it cannot be a request body."),
    };
}

/// Encode a request body value (declared type `BT`, sugar already applied at
/// the declaration site: plain `T` values arrive as `T`, codec values as the
/// envelope). Streams never come through here.
pub fn encode(comptime BT: type, value: anytype, writer: *std.Io.Writer) !void {
    switch (comptime classify(BT)) {
        .codec => {
            if (comptime !codecCanWrite(BT))
                @compileError("Codec '" ++ @typeName(BT) ++ "' implements no `write`; it cannot be a request body.");
            try value.write(writer);
        },
        .plain_json => {
            const boxed = Json(BT){ .value = value };
            try boxed.write(writer);
        },
        .raw_any => try writer.writeAll(value),
        .stream => @compileError("Streaming bodies are driver-handled; encode must not see them."),
        .one_of => @compileError("OneOf is a response-side construct; it cannot be a request body."),
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const t = std.testing;

const Report = struct { total: u32 };

test "Json roundtrip" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();

    var w = std.Io.Writer.Allocating.init(arena.allocator());
    const boxed = Json(Report){ .value = .{ .total = 42 } };
    try boxed.write(&w.writer);
    try t.expectEqualStrings(
        \\{"total":42}
    , w.written());

    var r = std.Io.Reader.fixed(w.written());
    const back = try Json(Report).read(&r, arena.allocator());
    try t.expectEqual(@as(u32, 42), back.value.total);
}

test "Raw roundtrip keeps bytes verbatim" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();

    var w = std.Io.Writer.Allocating.init(arena.allocator());
    const boxed = Raw("text/csv"){ .value = "a,b\n1,2\n" };
    try boxed.write(&w.writer);

    var r = std.Io.Reader.fixed(w.written());
    const back = try Raw("text/csv").read(&r, arena.allocator());
    try t.expectEqualStrings("a,b\n1,2\n", back.value);
}

test "classify" {
    try t.expectEqual(BodyKind.codec, classify(Json(Report)));
    try t.expectEqual(BodyKind.codec, classify(Raw("text/csv")));
    try t.expectEqual(BodyKind.one_of, classify(OneOf(&.{Json(Report)})));
    try t.expectEqual(BodyKind.raw_any, classify([]const u8));
    try t.expectEqual(BodyKind.stream, classify(*std.Io.Reader));
    try t.expectEqual(BodyKind.stream, classify(StreamBody));
    try t.expectEqual(BodyKind.plain_json, classify(Report));
}

test "OneOf dispatches on content type" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const O = OneOf(&.{ Json(Report), Raw("text/csv") });

    var r1 = std.Io.Reader.fixed(
        \\{"total":7}
    );
    const j = try O.decode("application/json", &r1, arena.allocator());
    try t.expectEqual(@as(u32, 7), j.value.@"application/json".total);

    var r2 = std.Io.Reader.fixed("a,b\n");
    const c = try O.decode("text/csv", &r2, arena.allocator());
    try t.expectEqualStrings("a,b\n", c.value.@"text/csv");
}

test "OneOf strips content-type parameters" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const O = OneOf(&.{Json(Report)});

    var r = std.Io.Reader.fixed(
        \\{"total":1}
    );
    const j = try O.decode("application/json; charset=utf-8", &r, arena.allocator());
    try t.expectEqual(@as(u32, 1), j.value.@"application/json".total);
}

test "OneOf rejects unknown and missing content types" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const O = OneOf(&.{Json(Report)});

    var r = std.Io.Reader.fixed("x");
    try t.expectError(error.UnexpectedContentType, O.decode("text/html", &r, arena.allocator()));
    try t.expectError(error.UnexpectedContentType, O.decode(null, &r, arena.allocator()));
}

test "deriveAccept" {
    try t.expectEqualStrings(
        "application/json",
        comptime deriveAccept(&.{Json(Report)}),
    );
    // Plain types are Json sugar; duplicates collapse; declaration order holds.
    try t.expectEqualStrings(
        "application/json, text/csv, */*",
        comptime deriveAccept(&.{ Report, Json(Report), Raw("text/csv"), []const u8 }),
    );
    // OneOf contributes every member.
    try t.expectEqualStrings(
        "application/json, text/csv",
        comptime deriveAccept(&.{OneOf(&.{ Json(Report), Raw("text/csv") })}),
    );
    // No response handlers with bodies at all.
    try t.expectEqualStrings("*/*", comptime deriveAccept(&.{}));
}

test "decodeAs plain type is Json sugar and yields the inner value" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var r = std.Io.Reader.fixed(
        \\{"total":9}
    );
    const v = try decodeAs(Report, &r, arena.allocator(), "application/json");
    try t.expectEqual(@as(u32, 9), v.total);
}

test "decodeAs raw bytes" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var r = std.Io.Reader.fixed("whatever");
    const v = try decodeAs([]const u8, &r, arena.allocator(), "application/x-thing");
    try t.expectEqualStrings("whatever", v);
}

test "encode plain value as Json sugar" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var w = std.Io.Writer.Allocating.init(arena.allocator());
    try encode(Report, Report{ .total = 3 }, &w.writer);
    try t.expectEqualStrings(
        \\{"total":3}
    , w.written());
    try t.expectEqualStrings("application/json", requestContentType(Report).?);
    try t.expectEqualStrings("application/octet-stream", requestContentType([]const u8).?);
}

test {
    std.testing.refAllDecls(@This());
}
