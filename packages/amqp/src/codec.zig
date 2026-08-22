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

//! Payload encode/decode for the AMQP driver.
//!
//! Egress defaults to ZPack for schema types that support it and JSON for
//! everything else; ingress dispatches on the message content type, so
//! `application/json` peers keep working. ZPack support is probed
//! structurally (`@hasDecl`): the driver has no zettel dependency, and
//! handwritten `Schema()` payloads simply lack the decls.

const std = @import("std");
const core = @import("kw-core");

const schema = core.schema;

/// A serialized payload together with the content type describing it.
pub const EncodedPayload = struct {
    body: []const u8,
    content_type: []const u8,
};

fn zpackEncodable(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "pack");
}

fn zpackDecodable(comptime T: type) bool {
    if (@typeInfo(T) != .@"struct") return false;
    return @hasDecl(T, "unpackCompatBytes") or @hasDecl(T, "unpackBytes");
}

/// Serialize `value` into the wire form selected by `override`, or by the
/// driver default when null: zpack when the type supports it, JSON
/// otherwise. Allocates into `alloc`; publish paths pass a per-event arena.
pub fn encodePayload(
    value: anytype,
    alloc: std.mem.Allocator,
    override: ?schema.Encoding,
) !EncodedPayload {
    const T = @TypeOf(value);
    const encodable = comptime zpackEncodable(T);
    const encoding: schema.Encoding = override orelse if (encodable) .zpack else .json;

    switch (encoding) {
        .zpack => {
            if (comptime encodable) {
                var zctx: schema.Context = .{ .allocator = alloc };
                return .{
                    .body = try value.pack(&zctx),
                    .content_type = schema.content_type_zpack,
                };
            } else {
                std.log.warn(
                    "zpack requested for {s}, which does not support it; sending JSON.",
                    .{@typeName(T)},
                );
                return encodeJson(value, alloc);
            }
        },
        .json => return encodeJson(value, alloc),
    }
}

fn encodeJson(value: anytype, alloc: std.mem.Allocator) !EncodedPayload {
    const fmt = std.json.fmt(value, .{});
    var writer = std.io.Writer.Allocating.init(alloc);
    defer writer.deinit();
    try fmt.format(&writer.writer);
    return .{
        .body = try writer.toOwnedSlice(),
        .content_type = schema.content_type_json,
    };
}

/// A decoded payload owning its allocations, mirroring std.json.Parsed.
pub fn Decoded(comptime T: type) type {
    return struct {
        arena: *std.heap.ArenaAllocator,
        value: T,

        pub fn deinit(self: @This()) void {
            const gpa = self.arena.child_allocator;
            self.arena.deinit();
            gpa.destroy(self.arena);
        }
    };
}

const WireFormat = enum { json, zpack, unknown };

fn wireFormat(content_type: ?[]const u8) WireFormat {
    const ct = content_type orelse return .unknown;
    const base = baseContentType(ct);
    if (std.ascii.eqlIgnoreCase(base, schema.content_type_json)) return .json;
    if (std.ascii.eqlIgnoreCase(base, schema.content_type_zpack)) return .zpack;
    return .unknown;
}

/// The media type without parameters: "application/json;charset=utf-8"
/// negotiates the same as "application/json".
fn baseContentType(content_type: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, content_type, ';') orelse content_type.len;
    return std.mem.trim(u8, content_type[0..end], " \t");
}

/// Deserialize `body` as `T`, dispatching on the content type:
/// `application/json` parses as JSON (strict-then-lenient),
/// `application/zpack` decodes any published schema version and migrates it
/// to `T`, and a missing or unknown content type is sniffed by the ZPCK
/// magic ("ZPCK" is never valid JSON) with JSON as the fallback.
pub fn decodePayload(
    comptime T: type,
    gpa: std.mem.Allocator,
    body: []const u8,
    content_type: ?[]const u8,
) !Decoded(T) {
    const use_zpack = switch (wireFormat(content_type)) {
        .json => false,
        .zpack => blk: {
            if (comptime !zpackDecodable(T)) {
                std.log.warn(
                    "Received a zpack message for {s}, which has no zpack decoder.",
                    .{@typeName(T)},
                );
                return error.UnsupportedContentType;
            }
            break :blk true;
        },
        .unknown => (comptime zpackDecodable(T)) and std.mem.startsWith(u8, body, "ZPCK"),
    };

    const arena = try gpa.create(std.heap.ArenaAllocator);
    errdefer gpa.destroy(arena);
    arena.* = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const alloc = arena.allocator();

    if (comptime zpackDecodable(T)) {
        if (use_zpack) {
            var zctx: schema.Context = .{ .allocator = alloc };
            const value = if (comptime @hasDecl(T, "unpackCompatBytes"))
                try T.unpackCompatBytes(&zctx, body)
            else
                try T.unpackBytes(&zctx, body);
            return .{ .arena = arena, .value = value };
        }
    }

    return .{ .arena = arena, .value = try core.json.parseLenient(T, alloc, body) };
}

const PlainV1 = struct {
    schema_version: u32 = 1,
    schema_name: []const u8 = "plain",
    count: u32 = 0,
};

fn sampleUser() schema.User.V1 {
    return .{ .hostname = "host", .username = "user", .id = "u-1" };
}

test "encode defaults to zpack for schema types and reports the content type" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const encoded = try encodePayload(sampleUser(), arena.allocator(), null);
    try std.testing.expectEqualStrings(schema.content_type_zpack, encoded.content_type);
    try std.testing.expect(std.mem.startsWith(u8, encoded.body, "ZPCK"));
}

test "encode falls back to JSON for types without zpack support" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const encoded = try encodePayload(PlainV1{ .count = 3 }, arena.allocator(), null);
    try std.testing.expectEqualStrings(schema.content_type_json, encoded.content_type);
    try std.testing.expect(std.mem.indexOf(u8, encoded.body, "\"count\":3") != null);

    // Requesting zpack on such a type degrades to JSON instead of failing.
    const forced = try encodePayload(PlainV1{}, arena.allocator(), .zpack);
    try std.testing.expectEqualStrings(schema.content_type_json, forced.content_type);
}

test "encode honors a JSON override on a zpack-capable type" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const encoded = try encodePayload(sampleUser(), arena.allocator(), .json);
    try std.testing.expectEqualStrings(schema.content_type_json, encoded.content_type);
    try std.testing.expect(std.mem.indexOf(u8, encoded.body, "\"schema_name\":\"user\"") != null);
}

test "decode round-trips zpack under its content type, parameters stripped" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const encoded = try encodePayload(sampleUser(), arena.allocator(), null);

    inline for (.{ schema.content_type_zpack, "application/zpack;charset=binary" }) |ct| {
        const decoded = try decodePayload(schema.User.V1, std.testing.allocator, encoded.body, ct);
        defer decoded.deinit();
        try std.testing.expectEqualStrings("host", decoded.value.hostname);
        try std.testing.expectEqualStrings("u-1", decoded.value.id);
    }
}

test "decode sniffs the ZPCK magic when the content type is absent or foreign" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const encoded = try encodePayload(sampleUser(), arena.allocator(), null);

    inline for (.{ null, "application/octet-stream" }) |ct| {
        const decoded = try decodePayload(schema.User.V1, std.testing.allocator, encoded.body, ct);
        defer decoded.deinit();
        try std.testing.expectEqualStrings("user", decoded.value.username);
    }
}

test "decode keeps JSON working for tagged and untagged bodies" {
    const body =
        \\{"schema_version":1,"schema_name":"user","hostname":"h","username":"u","id":"i"}
    ;
    inline for (.{ schema.content_type_json, "application/json; charset=utf-8", null }) |ct| {
        const decoded = try decodePayload(schema.User.V1, std.testing.allocator, body, ct);
        defer decoded.deinit();
        try std.testing.expectEqualStrings("h", decoded.value.hostname);
    }
}

test "decode rejects zpack aimed at a JSON-only type" {
    try std.testing.expectError(
        error.UnsupportedContentType,
        decodePayload(PlainV1, std.testing.allocator, "ZPCK...", schema.content_type_zpack),
    );
}
