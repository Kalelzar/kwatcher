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
const relay = @import("relay.zig");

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
/// `<redacted NAME>`. `gpa` is thread-safe.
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
    // The client looks the provider's name up as it connects, and `cancel`
    // waits for that to end.
    var vtable: std.Io.VTable = undefined;
    var sending: Sending = .{ .gpa = gpa, .io = relay.withLookups(io, &vtable), .arena = arena, .request = request };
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

// ---------------------------------------------------------------------------

const testing = std.testing;
const net = std.Io.net;

/// The name server of the test, which alone knows `keycloak.test`; and an `Io`
/// whose own lookups last long. Neither is interrupted, as glibc's is not.
const Names = struct {
    const Queue = std.Io.Queue(net.HostName.LookupResult);
    const long: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } };

    var stalled: bool = false;
    var asked: std.atomic.Value(u32) = .init(0);
    var over: std.Io.Event = .unset;
    var vtable: std.Io.VTable = undefined;

    fn resolve(name: net.HostName, io: std.Io, resolved: *Queue, options: net.HostName.LookupOptions) net.HostName.LookupError!void {
        defer resolved.close(io);
        _ = asked.fetchAdd(1, .acq_rel);
        if (stalled) {
            over.waitTimeout(io, long) catch {};
            return error.NameServerFailure;
        }
        if (!std.mem.eql(u8, name.bytes, "keycloak.test")) return error.UnknownHostName;
        resolved.putOneUncancelable(io, .{ .address = .{ .ip4 = .loopback(options.port) } }) catch unreachable;
    }

    fn direct(_: ?*anyopaque, _: net.HostName, resolved: *Queue, _: net.HostName.LookupOptions) net.HostName.LookupError!void {
        const io = testing.io;
        defer resolved.close(io);
        const before = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(before);
        over.waitTimeout(io, long) catch {};
        return error.NameServerFailure;
    }
};

test "the provider's name is looked up once, by what connects to it, and for no longer than there is time" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    defer redact.forget();
    Names.vtable = testing.io.vtable.*;
    Names.vtable.netLookup = Names.direct;
    const io: std.Io = .{ .userdata = testing.io.userdata, .vtable = &Names.vtable };
    relay.Lookup.resolve = Names.resolve;
    defer relay.Lookup.resolve = net.HostName.lookup;
    // Lets go of the lookup that was given up.
    defer Names.over.set(testing.io);

    for ([_]bool{ false, true }) |stalled| {
        Names.stalled = stalled;
        Names.asked.store(0, .release);
        var up: forward.TestUpstream = undefined;
        const origin = try up.start("HTTP/1.1 200 OK\r\n\r\n{\"refresh_token\":\"t0k.en\"}");
        defer up.stop();
        up.release.set(testing.io);
        const authority = try arena.print("keycloak.test{s}", .{origin["http://127.0.0.1".len..]});
        const keycloak: Keycloak = .{ .upstream = try arena.print("http://{s}", .{authority}), .client_id = "kwspec" };

        const before = std.Io.Timestamp.now(io, .awake);
        const minted = try refreshToken(testing.allocator, io, arena, keycloak, "token", "user", "s3cr3t", 1000);
        const ms = before.durationTo(.now(io, .awake)).toMilliseconds();
        errdefer std.debug.print("stalled: {}, {d} ms, asked {d} times: {s}\n", .{ stalled, ms, Names.asked.load(.acquire), switch (minted) {
            inline else => |text| text,
        } });
        try testing.expect(ms < 3000);
        try testing.expectEqual(1, Names.asked.load(.acquire));
        if (stalled) {
            try testing.expectEqualStrings(try arena.print("http://{s} did not respond in 1000 ms", .{authority}), minted.refused);
            try testing.expectEqual(0, up.got.items.len);
        } else {
            try testing.expectEqualStrings("t0k.en", minted.token);
            // The provider is still asked by its name.
            up.serving.?.await(testing.io);
            up.serving = null;
            try testing.expect(std.mem.find(u8, up.got.items, try arena.print("\r\nhost: {s}\r\n", .{authority})) != null);
        }
    }
}
