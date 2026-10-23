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

//! URL construction: base_uri + path segments (captures user-supplied,
//! `[param]` segments resolved from the app RouteContext via the core
//! Resolver — the AMQP mechanism) + the typed query string.
//!
//! Unlike AMQP's routing keys there is no interning: URL values change per
//! request, so everything is assembled straight into the scope arena.

const std = @import("std");
const metac = @import("kw-core").meta;
const core = @import("kw-core");
const dep = core.deps;
const Resolver = core.resolver.Resolver;

const Route = @import("Route.zig");

/// Does the base URI carry a path component past `scheme://host[:port]`?
fn baseHasPath(base: []const u8) bool {
    const scheme_end = if (std.mem.find(u8, base, "://")) |i| i + 3 else 0;
    return std.mem.findScalarPos(u8, base, scheme_end, '/') != null;
}

/// RFC 3986 unreserved characters — everything else is percent-encoded.
/// Deliberately conservative: encoding a sub-delim that didn't strictly need
/// it is always valid.
fn isUnreserved(c: u8) bool {
    return switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '.', '_', '~' => true,
        else => false,
    };
}

fn writeEscaped(w: *std.Io.Writer, raw: []const u8) !void {
    try std.Uri.Component.percentEncode(w, raw, isUnreserved);
}

/// Format one path/query value: strings are percent-encoded, scalars are
/// rendered with their natural format.
fn writeValue(w: *std.Io.Writer, value: anytype) !void {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .int, .comptime_int => try w.print("{d}", .{value}),
        .float, .comptime_float => try w.print("{d}", .{value}),
        .bool => try w.writeAll(if (value) "true" else "false"),
        .@"enum" => try writeEscaped(w, @tagName(value)),
        .pointer => |p| {
            if (p.size == .slice and p.child == u8) {
                try writeEscaped(w, value);
            } else if (p.size == .one) {
                // String literals arrive as *const [N:0]u8.
                const ci = @typeInfo(p.child);
                if (ci == .array and ci.array.child == u8) {
                    try writeEscaped(w, value);
                } else {
                    @compileError("egress url: cannot format a value of type '" ++ @typeName(T) ++ "' into a URL");
                }
            } else {
                @compileError("egress url: cannot format a value of type '" ++ @typeName(T) ++ "' into a URL");
            }
        },
        else => @compileError("egress url: cannot format a value of type '" ++ @typeName(T) ++ "' into a URL"),
    }
}

/// Build the full request URL. `captures`/`query` are the *effective* values
/// (after any Request override); `Context` is the app RouteContext for
/// `[param]` segments, resolved through the injector like AMQP's
/// `{client.id}`.
pub fn build(
    comptime segments: []const Route.Segment,
    comptime Context: type,
    inj: *dep.DepCtx,
    base_uri: []const u8,
    captures: anytype,
    query: anytype,
    allocator: std.mem.Allocator,
) ![]const u8 {
    var out = std.Io.Writer.Allocating.init(allocator);
    errdefer out.deinit();
    const w = &out.writer;

    // The configured base may or may not end in '/'; path segments always
    // begin with one.
    const base = std.mem.trimEnd(u8, base_uri, "/");
    try w.writeAll(base);

    if (segments.len == 0) {
        // A zero-segment route against an origin-only base still needs a
        // request path; a base that already carries one (e.g. a full
        // endpoint URL via a `Request.base_uri` override) is used verbatim.
        if (!baseHasPath(base)) try w.writeAll("/");
    } else {
        inline for (segments) |seg| {
            switch (seg) {
                .static => |s| {
                    try w.writeAll("/");
                    try w.writeAll(s);
                },
                .capture => |name| {
                    try w.writeAll("/");
                    try writeValue(w, @field(captures, name));
                },
                .parameter => |spec| {
                    try w.writeAll("/");
                    const ctx = try inj.require(*Context);
                    const value = try Resolver(Context).resolve(inj, spec, ctx);
                    try writeValue(w, value);
                },
                .spread => |spec| {
                    const ctx = try inj.require(*Context);
                    const value = try Resolver(Context).resolve(inj, spec, ctx);
                    if (@TypeOf(value) != []const u8)
                        @compileError("egress url: spread parameter '[..." ++ spec ++
                            "]' must resolve to []const u8, got '" ++ @typeName(@TypeOf(value)) ++ "'");
                    // Verbatim splice: slashes intact, nothing escaped. A
                    // leading '/' is normalized away (the builder writes the
                    // separator); an empty value omits the segment entirely.
                    const trimmed = std.mem.trimStart(u8, value, "/");
                    if (trimmed.len != 0) {
                        try w.writeAll("/");
                        try w.writeAll(trimmed);
                    }
                },
            }
        }
    }

    try writeQuery(w, query);

    return out.toOwnedSlice();
}

/// Serialize a typed query struct: `?T = null` fields are omitted; names are
/// identifiers (URL-safe by construction), values are escaped.
pub fn writeQuery(w: *std.Io.Writer, query: anytype) !void {
    const Q = @TypeOf(query);
    if (@typeInfo(Q) != .@"struct")
        @compileError("egress url: query must be a struct, got '" ++ @typeName(Q) ++ "'");

    var first = true;
    inline for (metac.fields(Q)) |f| {
        const raw = @field(query, f.name);
        if (@typeInfo(f.type) == .optional) {
            if (raw == null) continue;
        }
        try w.writeAll(if (first) "?" else "&");
        first = false;
        try w.writeAll(f.name);
        try w.writeAll("=");
        if (@typeInfo(f.type) == .optional) {
            try writeValue(w, raw.?);
        } else {
            try writeValue(w, raw);
        }
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const t = std.testing;

fn allocated(allocator: std.mem.Allocator) std.Io.Writer.Allocating {
    return std.Io.Writer.Allocating.init(allocator);
}

test "static segments and captures" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();

    const segs = comptime Route.parse("GET /repos/{owner}/{id} @x").segments;
    const Ctx = struct {};
    var inj: core.deps.DepCtx = undefined; // never touched: no [param] segments
    const url = try build(
        segs,
        Ctx,
        &inj,
        "https://api.example.com",
        .{ .owner = "kalel zar", .id = @as(u64, 42) },
        .{},
        arena.allocator(),
    );
    try t.expectEqualStrings("https://api.example.com/repos/kalel%20zar/42", url);
}

test "query serialization skips null optionals and escapes values" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();

    var out = allocated(arena.allocator());
    try writeQuery(&out.writer, .{
        .include = true,
        .q = @as([]const u8, "a&b c"),
        .page = @as(?u32, null),
        .limit = @as(?u32, 5),
    });
    try t.expectEqualStrings("?include=true&q=a%26b%20c&limit=5", out.written());
}

test "empty query writes nothing" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var out = allocated(arena.allocator());
    try writeQuery(&out.writer, .{});
    try t.expectEqualStrings("", out.written());
}

test "trailing slash on base is normalized" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const segs = comptime Route.parse("GET /api/index @x").segments;
    var inj: core.deps.DepCtx = undefined;
    const url = try build(segs, struct {}, &inj, "http://localhost:2000/", .{}, .{}, arena.allocator());
    try t.expectEqualStrings("http://localhost:2000/api/index", url);
}

test "root path" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const segs = comptime Route.parse("GET / @x").segments;
    var inj: core.deps.DepCtx = undefined;
    const url = try build(segs, struct {}, &inj, "http://localhost:2000", .{}, .{}, arena.allocator());
    try t.expectEqualStrings("http://localhost:2000/", url);
}

test "zero-segment route uses a path-carrying base verbatim" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const segs = comptime Route.parse("GET / @x").segments;
    var inj: core.deps.DepCtx = undefined;
    // The jwks_uri case: a full endpoint URL arriving via base_uri override.
    const url = try build(segs, struct {}, &inj, "https://idp.test/realms/x/certs", .{}, .{}, arena.allocator());
    try t.expectEqualStrings("https://idp.test/realms/x/certs", url);
}
