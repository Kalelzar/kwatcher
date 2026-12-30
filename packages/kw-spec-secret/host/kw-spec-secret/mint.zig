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

//! A refresh token of a user, made by the Keycloak that a config names: the
//! password grant (RFC 6749, §4.3) of its test client. The request goes out
//! the way that of a suite's `(passthrough)` does (kwspec, `forward.zig`).

const std = @import("std");
const forward = @import("../kwspec/forward.zig");
const records = @import("../kwspec/records.zig");
const redact = @import("../kwspec/redact.zig");
const Keycloak = @import("config.zig").Keycloak;
const Lookup = @import("relay.zig").Lookup;

pub const Minted = union(enum) {
    token: []const u8,
    /// Why there is none, as text for the user.
    refused: []const u8,
};

/// The most the provider may respond with.
const limit = 1 << 20;

/// What a token endpoint responds (RFC 6749, §5).
const Response = struct {
    refresh_token: ?[]const u8 = null,
    access_token: ?[]const u8 = null,
    id_token: ?[]const u8 = null,
    @"error": ?[]const u8 = null,
};

/// A new refresh token of `user`, whose password is `password`; in `arena`. No
/// token of the response is in what the harness writes from here on, but
/// `<redacted NAME>`. `gpa` is as `Lookup` needs it.
pub fn refreshToken(gpa: std.mem.Allocator, io: std.Io, arena: std.mem.Allocator, keycloak: Keycloak, name: []const u8, user: []const u8, password: []const u8, timeout_ms: u32) !Minted {
    var form: std.ArrayList(u8) = .empty;
    for ([_]struct { []const u8, ?[]const u8 }{
        .{ "grant_type", "password" },
        .{ "client_id", keycloak.client_id },
        .{ "client_secret", keycloak.client_secret },
        .{ "username", user },
        .{ "password", password },
    }) |field| if (field[1]) |value| {
        try form.print(arena, "{s}{s}={s}", .{ if (form.items.len > 0) "&" else "", field[0], try encoded(arena, value) });
    };
    // Of its URL the forward keeps what comes after the origin.
    const url = try arena.print("http://keycloak/realms/{s}/protocol/openid-connect/token", .{try encoded(arena, keycloak.realm)});
    const request = try forward.requestOf(arena, keycloak.upstream, &.{
        .channel = "keycloak",
        .driver = .http_client,
        .op = "request",
        .correlation = null,
        .fields = &.{ .{ .name = "method", .value = "POST" }, .{ .name = "url", .value = url } },
        .headers = &.{ .{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" }, .{ .name = "Accept", .value = "application/json" } },
        .body = form.items,
    });

    const limited: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(timeout_ms), .clock = .awake } };
    const deadline = limited.toDeadline(io);
    // The one of `forward.send` cannot be interrupted everywhere: it is not
    // begun where no name server answers.
    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const host = try std.Io.net.HostName.fromUri(request.uri, &host_buf);
    const lookup: *Lookup = try .start(gpa, host.bytes, request.uri.port orelse 443);
    defer lookup.leave();
    lookup.done.waitTimeout(io, deadline) catch |err| return silent(arena, keycloak, timeout_ms, err);
    lookup.result catch |err| return refused(arena, "{s} cannot be reached: {t}", .{ keycloak.upstream, err });

    var sending: Sending = .{ .gpa = gpa, .io = io, .arena = arena, .request = request };
    var task = try io.concurrent(Sending.run, .{&sending});
    defer _ = task.cancel(io) catch {};
    sending.done.waitTimeout(io, deadline) catch |err| return silent(arena, keycloak, timeout_ms, err);
    const response = task.await(io) catch |err| return refused(arena, "{s} cannot be reached, or failed: {t}", .{ keycloak.upstream, err });

    const got: Response = std.json.parseFromSliceLeaky(Response, arena, response.body, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => .{},
    };
    for ([_]?[]const u8{ got.id_token, got.access_token, got.refresh_token }) |token| try redact.add(name, token orelse "");
    if (response.status != 200) return refused(arena, "{s} answered {d} {s} to the password grant of the client {s} in the realm {s}", .{
        keycloak.upstream, response.status, codeOf(got) orelse "without an error code", keycloak.client_id, keycloak.realm,
    });
    const token = got.refresh_token orelse "";
    if (token.len == 0) return refused(arena, "{s} gave the client {s} in the realm {s} no refresh token", .{ keycloak.upstream, keycloak.client_id, keycloak.realm });
    return .{ .token = token };
}

fn silent(arena: std.mem.Allocator, keycloak: Keycloak, timeout_ms: u32, err: error{ Timeout, Canceled }) error{ OutOfMemory, Canceled }!Minted {
    return switch (err) {
        error.Timeout => refused(arena, "{s} did not respond in {d} ms", .{ keycloak.upstream, timeout_ms }),
        error.Canceled => error.Canceled,
    };
}

fn refused(arena: std.mem.Allocator, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!Minted {
    return .{ .refused = try arena.print(fmt, args) };
}

/// The code of an error response, `invalid_grant`. Null for what looks like
/// none: the request had a password, and the text may be made of it.
fn codeOf(response: Response) ?[]const u8 {
    const codes = [_][]const u8{ "invalid_request", "invalid_client", "invalid_grant", "unauthorized_client", "unsupported_grant_type", "invalid_scope" };
    for (codes) |code| if (std.mem.eql(u8, code, response.@"error" orelse return null)) return code;
    return null;
}

const Sending = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    arena: std.mem.Allocator,
    request: forward.Request,
    reached: std.atomic.Value(bool) = .init(false),
    done: std.Io.Event = .unset,

    fn run(s: *Sending) anyerror!*records.Record {
        defer s.done.set(s.io);
        return forward.send(s.gpa, s.io, s.arena, s.request, limit, &s.reached);
    }
};

/// `text` as a form or a path has it.
fn encoded(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (text) |c| {
        if (std.ascii.isAlphanumeric(c) or std.mem.findScalar(u8, "-._~", c) != null) try out.append(arena, c) else try out.print(arena, "%{X:0>2}", .{c});
    }
    return out.items;
}
