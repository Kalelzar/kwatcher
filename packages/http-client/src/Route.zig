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

//! Egress route strings, parsed by the SHARED grammar (kw-http-core — one
//! lexer/parser for both HTTP drivers) and flattened here into the egress
//! route shape. This file is the egress *generation stage*: it decides what
//! the AST means for constructed URLs, and rejects the productions that only
//! make sense for matching:
//!
//! - No wildcard captures (`{*x}`) and no compound segments
//!   (`player-{id}-active`): egress URLs are constructed, not matched.
//! - `CONNECT`/`TRACE` parse (the grammar allows them) but are rejected
//!   here: nothing in the egress driver's model can use them.
//! - `[...spread]` carries the egress meaning: the resolved value (must be
//!   `[]const u8`) is spliced into the URL verbatim — slashes intact, NO
//!   percent-encoding — for runtime-configured path shapes (e.g. an OIDC
//!   well-known path). Because nothing is escaped, a spread value must never
//!   carry user input: it is URL injection by construction. Context values
//!   are app-owned, same trust model as AMQP's `{client.id}` params.
//! - `!` after the verb is the norecord modifier: the flag only lands in
//!   route metadata, reserved for the future KWRC durable-recording
//!   mechanism (kwev records every handled event unconditionally, by
//!   design).

const std = @import("std");
const metac = @import("kw-core").meta;
const grammar = @import("kw-http-core").grammar;

pub const Segment = union(enum) {
    static: []const u8,
    /// User-supplied at send time; typed by the operation route's Ctx.
    capture: []const u8,
    /// Context-resolved at request time (resolver DirectPath),
    /// percent-encoded as one segment.
    parameter: []const u8,
    /// Context-resolved at request time, spliced into the URL verbatim
    /// (must resolve to `[]const u8`; slashes intact, no encoding; a
    /// leading '/' is normalized away; empty omits the segment).
    spread: []const u8,
};

pub const Parsed = struct {
    /// The full declaration name (docindex key).
    raw: []const u8,
    /// `@Name`, or `raw` when no name was given.
    id: []const u8,
    method: std.http.Method,
    provide: bool,
    norecord: bool,
    segments: []const Segment,
    /// Capture names in path order.
    capture_names: []const []const u8,
    /// Parameter resolver paths in path order (single-segment and spread).
    param_specs: []const []const u8,
};

/// Cheap prefix check used by `From` to skip helper declarations (schemas,
/// shared types) without erroring. Only names that pass enter `parse`, whose
/// errors then fire with full context. CONNECT/TRACE pass the check on
/// purpose: they must reach the targeted rejection rather than be silently
/// skipped.
pub fn looksLikeRoute(comptime name: []const u8) bool {
    comptime {
        var rest: []const u8 = name;
        if (std.mem.startsWith(u8, rest, "PROVIDE ")) rest = rest["PROVIDE ".len..];
        for (.{ "GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS", "CONNECT", "TRACE" }) |v| {
            if (std.mem.startsWith(u8, rest, v)) {
                const tail = rest[v.len..];
                if (tail.len > 0 and (tail[0] == ' ' or tail[0] == '!')) return true;
            }
        }
        return false;
    }
}

const Flat = struct {
    segments: []const Segment,
    captures: []const []const u8,
    params: []const []const u8,
};

const empty_flat = Flat{ .segments = &.{}, .captures = &.{}, .params = &.{} };

fn flatten(comptime node: *const grammar.Parser.Node, comptime buffer: []const u8) Flat {
    comptime {
        switch (node.*) {
            .root => return empty_flat,
            .static_path_segment => |s| {
                const rest = if (s.next) |n| flatten(n, buffer) else empty_flat;
                return .{
                    .segments = &[_]Segment{.{ .static = s.segm }} ++ rest.segments,
                    .captures = rest.captures,
                    .params = rest.params,
                };
            },
            .path_capture => |c| {
                if (c.wildcard)
                    @compileError("egress route '" ++ buffer ++
                        "': wildcard captures are not allowed: egress URLs are constructed, not matched");
                const rest = if (c.next) |n| flatten(n, buffer) else empty_flat;
                return .{
                    .segments = &[_]Segment{.{ .capture = c.pattern }} ++ rest.segments,
                    .captures = &[_][]const u8{c.pattern} ++ rest.captures,
                    .params = rest.params,
                };
            },
            .path_parameter => |p| {
                const rest = if (p.next) |n| flatten(n, buffer) else empty_flat;
                const seg: Segment = if (p.spread) .{ .spread = p.pattern } else .{ .parameter = p.pattern };
                return .{
                    .segments = &[_]Segment{seg} ++ rest.segments,
                    .captures = rest.captures,
                    .params = &[_][]const u8{p.pattern} ++ rest.params,
                };
            },
            .composite_segment => @compileError("egress route '" ++ buffer ++
                "': compound segments (static text mixed with '{...}' or '[...]') are not supported in egress routes"),
            .route => @compileError("egress route '" ++ buffer ++ "': nested route node (parser bug)"),
        }
    }
}

pub fn parse(comptime buffer: []const u8) Parsed {
    comptime {
        @setEvalBranchQuota(buffer.len * 60 + 4000);
        const node = grammar.Parser.parse(buffer);
        if (std.meta.activeTag(node) != .route)
            @compileError("egress route '" ++ buffer ++ "': expected the declaration to parse into a route");
        const route = node.route;

        const method: std.http.Method = switch (route.verb) {
            .get => .GET,
            .post => .POST,
            .put => .PUT,
            .patch => .PATCH,
            .delete => .DELETE,
            .head => .HEAD,
            .options => .OPTIONS,
            .connect, .trace => @compileError("egress route '" ++ buffer ++ "': " ++
                @tagName(route.verb) ++ " is not offered: nothing in the egress driver's model can use it"),
        };

        const flat = flatten(route.path, buffer);

        return .{
            .raw = buffer,
            .id = route.identifier orelse buffer,
            .method = method,
            .provide = route.modifiers.provider,
            .norecord = route.modifiers.norecord,
            .segments = flat.segments,
            .capture_names = flat.captures,
            .param_specs = flat.params,
        };
    }
}

test "simple get" {
    const r = comptime parse("GET /api/index @index");
    try std.testing.expectEqual(std.http.Method.GET, r.method);
    try std.testing.expect(!r.provide);
    try std.testing.expect(!r.norecord);
    try std.testing.expectEqualStrings("index", r.id);
    try std.testing.expectEqualStrings("GET /api/index @index", r.raw);
    try std.testing.expectEqual(2, r.segments.len);
    try std.testing.expectEqualStrings("api", r.segments[0].static);
    try std.testing.expectEqualStrings("index", r.segments[1].static);
}

test "id falls back to the raw declaration string" {
    const r = comptime parse("GET /api/users/{id}");
    try std.testing.expectEqualStrings("GET /api/users/{id}", r.id);
}

test "provide modifier" {
    const r = comptime parse("PROVIDE GET /api/users @users");
    try std.testing.expect(r.provide);
    try std.testing.expectEqual(std.http.Method.GET, r.method);
    try std.testing.expectEqualStrings("users", r.id);
}

test "norecord modifier" {
    const r = comptime parse("POST! /api/audit @audit");
    try std.testing.expect(r.norecord);
    try std.testing.expectEqual(std.http.Method.POST, r.method);
}

test "provide and norecord combine" {
    const r = comptime parse("PROVIDE GET! /api/users @users");
    try std.testing.expect(r.provide);
    try std.testing.expect(r.norecord);
}

test "captures and parameters extract in path order" {
    const r = comptime parse("GET /repos/{owner}/{repo}/issues/{id} @getIssue");
    try std.testing.expectEqual(5, r.segments.len);
    try std.testing.expectEqual(3, r.capture_names.len);
    try std.testing.expectEqualStrings("owner", r.capture_names[0]);
    try std.testing.expectEqualStrings("repo", r.capture_names[1]);
    try std.testing.expectEqualStrings("id", r.capture_names[2]);
    try std.testing.expectEqualStrings("issues", r.segments[3].static);
}

test "context parameter segments" {
    const r = comptime parse("GET /api/clients/[client.id]/profile @profile");
    try std.testing.expectEqual(4, r.segments.len);
    try std.testing.expectEqual(1, r.param_specs.len);
    try std.testing.expectEqualStrings("client.id", r.param_specs[0]);
    try std.testing.expectEqualStrings("client.id", r.segments[2].parameter);
}

test "spread parameter segments splice literally" {
    const r = comptime parse("GET /[...auth.wellKnownPath] @discovery");
    try std.testing.expectEqual(1, r.segments.len);
    try std.testing.expectEqualStrings("auth.wellKnownPath", r.segments[0].spread);
    try std.testing.expectEqual(1, r.param_specs.len);
    try std.testing.expectEqualStrings("auth.wellKnownPath", r.param_specs[0]);
}

test "spread combines with static and encoded segments" {
    const r = comptime parse("GET /api/[...proxy.prefix]/{id} @byId");
    try std.testing.expectEqualStrings("api", r.segments[0].static);
    try std.testing.expectEqualStrings("proxy.prefix", r.segments[1].spread);
    try std.testing.expectEqualStrings("id", r.segments[2].capture);
}

test "root path" {
    const r = comptime parse("GET / @health");
    try std.testing.expectEqual(0, r.segments.len);
    try std.testing.expectEqualStrings("health", r.id);
}

test "static segments may contain dots" {
    const r = comptime parse("GET /docs/openapi.json @spec");
    try std.testing.expectEqualStrings("openapi.json", r.segments[1].static);
}

test "all verbs" {
    try std.testing.expectEqual(std.http.Method.PUT, comptime parse("PUT /a").method);
    try std.testing.expectEqual(std.http.Method.PATCH, comptime parse("PATCH /a").method);
    try std.testing.expectEqual(std.http.Method.DELETE, comptime parse("DELETE /a").method);
    try std.testing.expectEqual(std.http.Method.HEAD, comptime parse("HEAD /a").method);
    try std.testing.expectEqual(std.http.Method.OPTIONS, comptime parse("OPTIONS /a").method);
}

test "looksLikeRoute accepts routes and rejects helpers" {
    comptime {
        std.debug.assert(looksLikeRoute("GET /api"));
        std.debug.assert(looksLikeRoute("POST! /api @x"));
        std.debug.assert(looksLikeRoute("PROVIDE GET /api @x"));
        // CONNECT/TRACE pass the pre-check so parse can reject them loudly.
        std.debug.assert(looksLikeRoute("CONNECT /api"));
        // Helper decls do not look like routes.
        std.debug.assert(!looksLikeRoute("Ctx"));
        std.debug.assert(!looksLikeRoute("Issue"));
        std.debug.assert(!looksLikeRoute("GETTER"));
        std.debug.assert(!looksLikeRoute("GetIssue"));
    }
}

test {
    metac.refAllDeclsRecursive(@This());
}

// Rejections that are compile-errors-by-construction (Zig has no
// expectCompileError); kept here as documentation and for manual
// verification during development:
//
//   parse("CONNECT /api")               → "CONNECT is not offered..."
//   parse("GET /{*rest}")               → "wildcard captures are not allowed..."
//   parse("GET /player-{id}-active")    → "compound segments ... are not supported..."
//   parse("GET api")                    → grammar: "Expected an http verb..." (path must start with '/')
