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

const ClientRegistry = @This();
const std = @import("std");
const schema = @import("kw-core").schema;
const RegistrationState = @import("kw-cr-schema").kwatcher.protocol.client_registration.RegistrationState;

/// "anon_" ++ name (truncated to fit) ++ "_" ++ 16 hex chars of randomness,
/// padded with `placeholder_pad` to a fixed width so consumers never need
/// the structure to know the length.
pub const placeholder_capacity = 64;
const placeholder_overhead = "anon_".len + "_".len + 16;
// Must stay printable ASCII: the id is embedded in JSON bodies and routing
// keys, so the pad can't be an invalid-UTF-8 byte or a topic wildcard.
const placeholder_pad: u8 = '=';

state: RegistrationState = .unregistered,
assigned_id: ?[]const u8,
assigned_id_mutex: std.Io.Mutex = .init,
placeholder_buf: [placeholder_capacity]u8 = undefined,
placeholder_ready: std.atomic.Value(bool) = .init(false),
placeholder_mutex: std.Io.Mutex = .init,

pub fn id(self: *const ClientRegistry, client: schema.ClientInfo) []const u8 {
    if (self.assigned_id) |aid| {
        return aid;
    } else {
        return client.id;
    }
}

pub fn assignId(self: *ClientRegistry, io: std.Io, allocator: std.mem.Allocator, new_id: []const u8) !void {
    const assigned = try allocator.dupe(u8, new_id);
    self.assigned_id_mutex.lockUncancelable(io);
    const previous = self.assigned_id;
    self.assigned_id = assigned;
    self.assigned_id_mutex.unlock(io);
    if (previous) |old| allocator.free(old);
}

pub fn copyMetricsId(owner: *anyopaque, io: std.Io, scratch: std.mem.Allocator, name: []const u8) std.mem.Allocator.Error![]const u8 {
    const self: *ClientRegistry = @ptrCast(@alignCast(owner));
    self.assigned_id_mutex.lockUncancelable(io);
    defer self.assigned_id_mutex.unlock(io);
    return scratch.dupe(u8, self.assigned_id orelse self.placeholder(io, name));
}

/// The unique pre-ack placeholder id ("anon_{name}_{16 hex chars}" padded
/// to `placeholder_capacity`). Generated once per registry and stable
/// afterwards: the announce reply_to and the `client.ack.{client.id}`
/// consumer binding both flow from it and must agree, and two unregistered
/// clients must not share a binding (a direct exchange delivers to every
/// queue bound with the matching key, so a shared placeholder lets clients
/// adopt each other's assigned ids).
pub fn placeholder(self: *ClientRegistry, io: std.Io, name: []const u8) []const u8 {
    // Double-checked: the acquire load pairs with the release store below,
    // so a reader that sees `true` also sees the filled buffer. The mutex
    // is only ever taken on the one-time init path.
    if (!self.placeholder_ready.load(.acquire)) {
        self.placeholder_mutex.lockUncancelable(io);
        defer self.placeholder_mutex.unlock(io);
        if (!self.placeholder_ready.load(.unordered)) {
            const truncated = name[0..@min(name.len, placeholder_capacity - placeholder_overhead)];
            var nonce: u64 = undefined;
            io.random(std.mem.asBytes(&nonce));
            const written = std.fmt.bufPrint(
                &self.placeholder_buf,
                "anon_{s}_{x:0>16}",
                .{ truncated, nonce },
            ) catch unreachable;
            @memset(self.placeholder_buf[written.len..], placeholder_pad);
            self.placeholder_ready.store(true, .release);
        }
    }
    return &self.placeholder_buf;
}

test "placeholder is stable across calls and fixed-width" {
    var reg: ClientRegistry = .{ .assigned_id = null };
    const first = reg.placeholder(std.testing.io, "kwatcher-test");
    const second = reg.placeholder(std.testing.io, "kwatcher-test");
    try std.testing.expectEqualStrings(first, second);
    try std.testing.expectEqual(placeholder_capacity, first.len);
    try std.testing.expect(std.mem.startsWith(u8, first, "anon_kwatcher-test_"));
    try std.testing.expectEqual(placeholder_pad, first[first.len - 1]);
}

test "placeholder differs between registries" {
    var a: ClientRegistry = .{ .assigned_id = null };
    var b: ClientRegistry = .{ .assigned_id = null };
    try std.testing.expect(!std.mem.eql(u8, a.placeholder(std.testing.io, "kwatcher-test"), b.placeholder(std.testing.io, "kwatcher-test")));
}

test "placeholder truncates long names to capacity" {
    var reg: ClientRegistry = .{ .assigned_id = null };
    const long_name: [128]u8 = @splat('x');
    const result = reg.placeholder(std.testing.io, &long_name);
    try std.testing.expectEqual(placeholder_capacity, result.len);
    try std.testing.expect(std.mem.findScalar(u8, result, placeholder_pad) == null);
}
