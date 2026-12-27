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

const std = @import("std");
const http = @import("../template.zig");

const Route = http.RouteGen.Route;

const RouteState = enum {
    static,
    capture,
    wildcard,
};

const RouteGroup = struct {
    prefix: []const u8,
    routes: []const type,
};

const Grouped = struct {
    static: []const RouteGroup,
    capture: []const type,
    wildcard: []const type,
    parameter: []const type,
};

fn groupBySegments(
    comptime routes: []const type,
    comptime offs: usize,
) Grouped {
    comptime var buckets: usize = 0;
    comptime var grouped_routes: [routes.len]RouteGroup = undefined;
    comptime var grouped_captures: []const type = &.{};
    comptime var grouped_wildcards: []const type = &.{};
    outer: inline for (routes) |r| {
        if (comptime r.inner.path.len <= offs) @compileError("BAD! A route was too short for the grouping.");
        switch (r.inner.path[offs]) {
            .static => |s| {
                inline for (0..buckets) |i| {
                    const bucket = grouped_routes[i];
                    const prefix = bucket.prefix;
                    if (comptime std.mem.eql(u8, prefix, s)) {
                        grouped_routes[i].routes = bucket.routes ++ .{r};
                        continue :outer;
                    }
                }
                grouped_routes[buckets] = .{
                    .prefix = s,
                    .routes = &.{r},
                };
                buckets += 1;
            },
            .capture => |c| {
                if (comptime c.wildcard) {
                    grouped_wildcards = grouped_wildcards ++ .{r};
                } else {
                    grouped_captures = grouped_captures ++ .{r};
                }
            },
            else => {}, // TODO
        }
    }

    return .{
        .static = grouped_routes[0..buckets],
        .capture = grouped_captures,
        .wildcard = grouped_wildcards,
        .parameter = &.{},
    };
}

fn terminalSegments(
    comptime routes: []const type,
    comptime offs: usize,
) struct { []const type, []const type } {
    comptime var end_routes: []const type = &.{};
    comptime var other: []const type = &.{};
    inline for (routes) |r| {
        if (comptime r.inner.path.len <= offs) {
            end_routes = end_routes ++ .{r};
        } else {
            other = other ++ .{r};
        }
    }

    return .{ end_routes, other };
}

fn Enumize(comptime strs: []const RouteGroup) type {
    var names: [strs.len + 1][:0]const u8 = undefined;
    var values: [strs.len + 1]u8 = undefined;
    names[0] = "$__none_%_reserved__";
    values[0] = 0;
    for (strs, 1..) |str, i| {
        names[i] = @ptrCast(str.prefix ++ .{0});
        values[i] = i;
    }

    const field_names = names;
    const field_values = values;
    return @Enum(
        u8,
        .exhaustive,
        &field_names,
        &field_values,
    );
}

fn Map(comptime strs: []const RouteGroup) std.StaticStringMap(Enumize(strs)) {
    var res: [strs.len]struct { []const u8, Enumize(strs) } = undefined;
    for (strs, 0..) |str, i| {
        res[i] = .{ str.prefix, @fromBackingInt(@intCast(i + 1)) };
    }

    return .initComptime(res);
}

fn conflictingRoutes(comptime routes: []const type) noreturn {
    comptime var affected: []const u8 = "";
    inline for (routes) |T| {
        affected = affected ++ "\n\t" ++ T.id;
    }
    @compileError("Conflicting routes:" ++ affected);
}

/// Match `incoming` (a path without its leading slash) against `routes`.
/// At every segment a static match is preferred over a `{capture}`, and both
/// over a `{*wildcard}`; when the preferred branch has no match further down,
/// the next one is tried. A wildcard captures the rest of the path verbatim,
/// slashes included, and the rest may be empty.
pub fn route(
    comptime routes: []const type,
    comptime offs: usize,
    capture_buffer: [][]const u8,
    capture_index: usize,
    incoming: []const u8,
    runtime_offs: usize,
) ?struct { key: []const u8, captures: []const []const u8 } {
    const terminal, const nonterminal = comptime terminalSegments(routes, offs);
    if (comptime terminal.len > 1) comptime conflictingRoutes(terminal);

    if (comptime terminal.len == 1) {
        if (runtime_offs >= incoming.len) {
            // std.log.debug("Matched: {s}", .{terminal[0].inner.identifier});
            // for (0..capture_index) |i| {
            //     // std.log.debug("\t Capture {d}: {s}", .{ i, capture_buffer[i] });
            // }
            return .{
                .key = terminal[0].inner.identifier,
                .captures = capture_buffer[0..capture_index],
            };
        }
    }

    const groups = comptime groupBySegments(nonterminal, offs);
    if (comptime groups.wildcard.len > 1) comptime conflictingRoutes(groups.wildcard);

    // One past the end when the last segment had no trailing slash.
    const rest = incoming[@min(runtime_offs, incoming.len)..];
    const raw = rest[0 .. std.mem.findScalar(u8, rest, '/') orelse rest.len];

    // At the end of the url only a wildcard can still match.
    const state: RouteState = if (rest.len == 0) .wildcard else .static;
    branch: switch (state) {
        .static => {
            // inline for (groups.static) |g| {
            //     // std.log.debug("[{d}] Group: {s}", .{ g.routes.len, g.prefix });
            // }

            if (comptime groups.static.len == 0) {
                // std.log.debug("No more static groups. Bailing...", .{});
                continue :branch .capture;
            }

            const map = comptime Map(groups.static);

            const match = map.get(raw);
            if (match == null) {
                // std.log.debug(
                //     "[{d}..{d}]Could not match {s} | Tried segment {s}",
                //     .{ runtime_offs, boundary_offs, incoming, raw },
                // );
                continue :branch .capture;
            }

            switch (match.?) {
                inline else => |m| {
                    // std.log.debug("Segment {d} matched against {t}", .{ offs, m });
                    const g = @backingInt(m) -| 1;
                    return route(
                        groups.static[g].routes,
                        offs + 1,
                        capture_buffer,
                        capture_index,
                        incoming,
                        runtime_offs + groups.static[g].prefix.len + 1,
                    ) orelse continue :branch .capture;
                },
            }
        },
        .capture => {
            // std.log.debug(
            //     "[{d}] Capture Group: {s}",
            //     .{ groups.capture.len, raw },
            // );

            if (comptime groups.capture.len == 0) {
                // std.log.debug("No more captures. Bailing...", .{});
                continue :branch .wildcard;
            }

            capture_buffer[capture_index] = raw;

            //TODO: This needs to return multiple routes to account for ambiguous captures that only differ by type
            return route(
                groups.capture,
                offs + 1,
                capture_buffer,
                capture_index + 1,
                incoming,
                runtime_offs + raw.len + 1,
            ) orelse continue :branch .wildcard;
        },
        .wildcard => {
            if (comptime groups.wildcard.len == 0) return null;

            capture_buffer[capture_index] = rest;
            return .{
                .key = groups.wildcard[0].inner.identifier,
                .captures = capture_buffer[0 .. capture_index + 1],
            };
        },
    }
}

fn TestRoutes(comptime templates: []const []const u8) []const type {
    const Target = struct {
        captures: struct {
            id: []const u8,
            rest: []const u8,
        },
    };
    comptime var routes: []const type = &.{};
    inline for (templates) |template| {
        routes = routes ++ .{struct {
            pub const inner = http.RouteGen.genFor(struct {}, fn (Target) void, template);
            pub const id = inner.identifier;
        }};
    }
    return routes;
}

/// `incoming` is the path without its leading slash, as the driver passes it.
fn expectRoute(
    comptime templates: []const []const u8,
    incoming: []const u8,
    key: ?[]const u8,
    captures: []const []const u8,
) !void {
    var buf: [8][]const u8 = undefined;
    const match = route(comptime TestRoutes(templates), 0, &buf, 0, incoming, 0) orelse {
        return std.testing.expectEqual(null, key);
    };
    try std.testing.expectEqualStrings(key orelse return error.UnexpectedMatch, match.key);
    try std.testing.expectEqual(captures.len, match.captures.len);
    for (captures, match.captures) |expected, actual| {
        try std.testing.expectEqualStrings(expected, actual);
    }
}

test "wildcard captures the rest of the path verbatim" {
    const routes: []const []const u8 = &.{"GET /files/{*rest} @files"};
    try expectRoute(routes, "files/a", "files", &.{"a"});
    try expectRoute(routes, "files/a/b/c.txt", "files", &.{"a/b/c.txt"});
    try expectRoute(routes, "files/a//b/", "files", &.{"a//b/"});
    try expectRoute(routes, "other/a", null, &.{});
    try expectRoute(routes, "filesystem", null, &.{});
}

test "wildcard matches an empty rest" {
    const routes: []const []const u8 = &.{"GET /files/{*rest} @files"};
    try expectRoute(routes, "files", "files", &.{""});
    try expectRoute(routes, "files/", "files", &.{""});
    try expectRoute(routes, "", null, &.{});
}

test "wildcard at the root matches every path" {
    const routes: []const []const u8 = &.{"GET /{*rest} @all"};
    try expectRoute(routes, "", "all", &.{""});
    try expectRoute(routes, "a", "all", &.{"a"});
    try expectRoute(routes, "a/b/c", "all", &.{"a/b/c"});
}

test "wildcard follows captures" {
    const routes: []const []const u8 = &.{"GET /users/{id}/{*rest} @user"};
    try expectRoute(routes, "users/7/a/b", "user", &.{ "7", "a/b" });
    try expectRoute(routes, "users/7", "user", &.{ "7", "" });
    try expectRoute(routes, "users", null, &.{});
}

test "static and capture segments win over a wildcard" {
    const routes: []const []const u8 = &.{
        "GET /{*rest} @all",
        "GET /files @list",
        "GET /files/{id} @one",
        "GET /files/{id}/meta @meta",
        "GET /files/new @new",
    };
    try expectRoute(routes, "files", "list", &.{});
    try expectRoute(routes, "files/new", "new", &.{});
    try expectRoute(routes, "files/7", "one", &.{"7"});
    try expectRoute(routes, "files/7/meta", "meta", &.{"7"});
}

test "a dead end falls back to the nearest wildcard" {
    const routes: []const []const u8 = &.{
        "GET /{*rest} @all",
        "GET /files/{id}/meta @meta",
        "GET /files/new/draft @draft",
        "GET /files/new/{*rest} @new",
    };
    // Captures made on the abandoned branch must not leak into the result.
    try expectRoute(routes, "files/7/other", "all", &.{"files/7/other"});
    try expectRoute(routes, "files/7", "all", &.{"files/7"});
    try expectRoute(routes, "files", "all", &.{"files"});
    try expectRoute(routes, "files/new/draft", "draft", &.{});
    try expectRoute(routes, "files/new/draft/2", "new", &.{"draft/2"});
    try expectRoute(routes, "files/new/meta", "new", &.{"meta"});
}

test "routes without wildcards" {
    const routes: []const []const u8 = &.{
        "GET / @root",
        "GET /files/{id} @one",
        "GET /files/new/draft @draft",
    };
    try expectRoute(routes, "", "root", &.{});
    try expectRoute(routes, "files/7", "one", &.{"7"});
    try expectRoute(routes, "files/7/", "one", &.{"7"});
    try expectRoute(routes, "files/new", "one", &.{"new"});
    try expectRoute(routes, "files/7/8", null, &.{});
    try expectRoute(routes, "files", null, &.{});
}
