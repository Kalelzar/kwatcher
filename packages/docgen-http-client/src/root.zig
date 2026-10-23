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

//! `kw-docgen--http_client` — the build-time egress-HTTP docgen backend.
//!
//! One driver = one upstream = one generated document: an OpenAPI-shaped
//! "client of X" description of every egress route (method, path template,
//! request payload, per-status response payloads), written to
//! `openapi-client-<name>-<driver_key>-<version>.json`.
//!
//! Everything is matched *structurally* off the driver's route surface
//! (`R.id` / `R.method` / `R.meta` with raw/name/path/provide/norecord/
//! PayloadOut/Captures/Query/responses) — deliberately, so this build-time
//! module never depends on kw-http-client itself (the repo convention for
//! docgen backends). Codec envelopes surface their ContentType + inner
//! Value; OneOf becomes multiple content entries under one status.
//!
//! An introspection-UI tab (`kw-introspect--http_client` + `emitRuntime`)
//! is follow-up work; nothing here emits into the runtime manifest yet.

const std = @import("std");
const metac = @import("meta_compat.zig");
const docindex = @import("kw-docindex");

fn jsonStr(w: *std.Io.Writer, s: []const u8) !void {
    try std.json.fmt(s, .{}).format(w);
}

// -- structural codec probing (mirror of kw-http-client's classify) ---------

fn isCodec(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and
        @hasDecl(T, "ContentType") and
        @hasDecl(T, "Value") and
        @hasField(T, "value");
}

fn isOneOf(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "__kw_one_of");
}

/// A minimal JSON-schema reflection: enough for the payload shapes egress
/// routes deal in. Deliberately KNOWN-FUZZY, like the docindex schema
/// matching — the full shared-kernel reflection (kw-docschema) can replace
/// this when the introspection tab lands.
fn writeSchema(comptime T: type, w: *std.Io.Writer) anyerror!void {
    switch (@typeInfo(T)) {
        .int, .comptime_int => try w.writeAll("{\"type\":\"integer\"}"),
        .float, .comptime_float => try w.writeAll("{\"type\":\"number\"}"),
        .bool => try w.writeAll("{\"type\":\"boolean\"}"),
        .optional => |o| try writeSchema(o.child, w),
        .@"enum" => |e| {
            try w.writeAll("{\"type\":\"string\",\"enum\":[");
            inline for (metac.enumFieldsOf(e), 0..) |f, i| {
                if (i != 0) try w.writeAll(",");
                try jsonStr(w, f.name);
            }
            try w.writeAll("]}");
        },
        .pointer => |p| {
            if (p.size == .slice and p.child == u8) {
                try w.writeAll("{\"type\":\"string\"}");
            } else if (p.size == .slice) {
                try w.writeAll("{\"type\":\"array\",\"items\":");
                try writeSchema(p.child, w);
                try w.writeAll("}");
            } else {
                try w.writeAll("{}");
            }
        },
        .array => |a| {
            try w.writeAll("{\"type\":\"array\",\"items\":");
            try writeSchema(a.child, w);
            try w.writeAll("}");
        },
        .@"struct" => |s| {
            try w.writeAll("{\"type\":\"object\",\"properties\":{");
            inline for (metac.fieldsOf(s), 0..) |f, i| {
                if (i != 0) try w.writeAll(",");
                try jsonStr(w, f.name);
                try w.writeAll(":");
                try writeSchema(f.type, w);
            }
            try w.writeAll("}");
            var required = false;
            inline for (metac.fieldsOf(s)) |f| {
                if (f.default_value_ptr == null and @typeInfo(f.type) != .optional) required = true;
            }
            if (required) {
                try w.writeAll(",\"required\":[");
                var first = true;
                inline for (metac.fieldsOf(s)) |f| {
                    if (f.default_value_ptr == null and @typeInfo(f.type) != .optional) {
                        if (!first) try w.writeAll(",");
                        first = false;
                        try jsonStr(w, f.name);
                    }
                }
                try w.writeAll("]");
            }
            try w.writeAll("}");
        },
        else => try w.writeAll("{}"),
    }
}

/// One `content` object for a payload type: codec envelopes surface their
/// ContentType + inner Value, OneOf fans out per member, raw bytes and
/// streams degrade to untyped content.
fn writeContent(comptime T: type, w: *std.Io.Writer) anyerror!void {
    try w.writeAll("{");
    if (comptime isOneOf(T)) {
        inline for (T.Codecs, 0..) |C, i| {
            if (i != 0) try w.writeAll(",");
            try jsonStr(w, C.ContentType);
            try w.writeAll(":{\"schema\":");
            try writeSchema(C.Value, w);
            try w.writeAll("}");
        }
    } else if (comptime isCodec(T)) {
        try jsonStr(w, T.ContentType);
        try w.writeAll(":{\"schema\":");
        try writeSchema(T.Value, w);
        try w.writeAll("}");
    } else if (comptime T == []const u8 or T == *std.Io.Reader) {
        try w.writeAll("\"*/*\":{\"schema\":{\"type\":\"string\",\"format\":\"binary\"}}");
    } else {
        try w.writeAll("\"application/json\":{\"schema\":");
        try writeSchema(T, w);
        try w.writeAll("}");
    }
    try w.writeAll("}");
}

/// The response key for a handler match: direct statuses use the code,
/// classes the OpenAPI range form, the catch-alls x- extensions.
fn matchKey(comptime match: anytype, buf: []u8) []const u8 {
    return switch (match) {
        .direct => |status| std.fmt.bufPrint(buf, "{d}", .{@backingInt(status)}) catch unreachable,
        .class => |c| switch (c) {
            .success => "2XX",
            .redirect => "3XX",
            .client_error => "4XX",
            .server_error => "5XX",
        },
        .err => "x-error",
        .any => "x-any",
        .failed => "x-failed",
    };
}

pub fn docgen(
    comptime Driver: type,
    io: std.Io,
    out_dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    doc_index: *const docindex.DocIndex,
    name: []const u8,
    version_str: []const u8,
) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const file_name = try a.print("openapi-client-{s}-{s}-{s}.json", .{
        name,
        @tagName(Driver.key),
        version_str,
    });

    std.log.info("docgen-http-client: writing egress client document to '{s}'.", .{file_name});

    var file = try out_dir.createFile(io, file_name, .{});
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var writer = file.writer(io, &buf);
    const w = &writer.interface;

    try w.writeAll("{\"openapi\":\"3.2.0\",\"x-kw-document\":\"egress-client\",\"info\":{\"title\":");
    try jsonStr(w, try a.print("{s} egress client: {s}", .{ name, @tagName(Driver.key) }));
    try w.writeAll(",\"version\":");
    try jsonStr(w, version_str);
    try w.writeAll("},\"paths\":{");

    comptime var first_route = true;
    inline for (Driver.Routes, 0..) |R, ri| {
        const meta = R.meta;
        if (!first_route) try w.writeAll(",");
        first_route = false;

        // Two egress routes may share a path+method (e.g. a plain and a
        // PROVIDE fetch of the same endpoint) — JSON keys must not collide,
        // so later duplicates get an operation-id suffix.
        const path_key = comptime blk: {
            for (Driver.Routes[0..ri]) |P| {
                if (std.mem.eql(u8, P.meta.path, meta.path) and P.meta.method == meta.method) {
                    break :blk meta.path ++ "#" ++ meta.name;
                }
            }
            break :blk meta.path;
        };
        try jsonStr(w, path_key);
        try w.writeAll(":{");
        var method_buf: [16]u8 = undefined;
        const method_lower = std.ascii.lowerString(&method_buf, @tagName(meta.method));
        try jsonStr(w, method_lower);
        try w.writeAll(":{\"operationId\":");
        try jsonStr(w, meta.name);
        try w.writeAll(",\"x-kw-raw\":");
        try jsonStr(w, meta.raw);
        // Route doc comment, when the docindex mined one (exact raw-name match).
        if (doc_index.declDoc(meta.raw)) |doc| {
            try w.writeAll(",\"description\":");
            try jsonStr(w, doc);
        }
        try w.print(",\"x-kw-provide\":{},\"x-kw-norecord\":{}", .{ meta.provide, meta.norecord });

        // Path captures as parameters.
        if (comptime meta.Captures) |Captures| {
            try w.writeAll(",\"parameters\":[");
            inline for (metac.fields(Captures), 0..) |f, i| {
                if (i != 0) try w.writeAll(",");
                try w.writeAll("{\"name\":");
                try jsonStr(w, f.name);
                try w.writeAll(",\"in\":\"path\",\"required\":true,\"schema\":");
                try writeSchema(f.type, w);
                try w.writeAll("}");
            }
            if (comptime meta.Query) |Query| {
                inline for (metac.fields(Query)) |f| {
                    try w.writeAll(",{\"name\":");
                    try jsonStr(w, f.name);
                    try w.print(",\"in\":\"query\",\"required\":{},\"schema\":", .{@typeInfo(f.type) != .optional and f.default_value_ptr == null});
                    try writeSchema(f.type, w);
                    try w.writeAll("}");
                }
            }
            try w.writeAll("]");
        } else if (comptime meta.Query) |Query| {
            try w.writeAll(",\"parameters\":[");
            inline for (metac.fields(Query), 0..) |f, i| {
                if (i != 0) try w.writeAll(",");
                try w.writeAll("{\"name\":");
                try jsonStr(w, f.name);
                try w.print(",\"in\":\"query\",\"required\":{},\"schema\":", .{@typeInfo(f.type) != .optional and f.default_value_ptr == null});
                try writeSchema(f.type, w);
                try w.writeAll("}");
            }
            try w.writeAll("]");
        }

        if (comptime meta.PayloadOut) |Out| {
            try w.writeAll(",\"requestBody\":{\"content\":");
            try writeContent(Out, w);
            try w.writeAll("}");
        }

        try w.writeAll(",\"responses\":{");
        comptime var first_resp = true;
        inline for (meta.responses) |resp| {
            if (!first_resp) try w.writeAll(",");
            first_resp = false;
            var key_buf: [8]u8 = undefined;
            try jsonStr(w, matchKey(resp.match, &key_buf));
            try w.writeAll(":{\"description\":\"\"");
            if (comptime resp.PayloadIn) |In| {
                if (comptime In != *std.Io.Reader) {
                    try w.writeAll(",\"content\":");
                    try writeContent(In, w);
                }
            }
            try w.writeAll("}");
        }
        try w.writeAll("}}}");
    }

    try w.writeAll("}}\n");
    try w.flush();
}

comptime {
    std.testing.refAllDecls(@This());
}
