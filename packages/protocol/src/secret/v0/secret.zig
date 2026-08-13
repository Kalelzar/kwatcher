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

pub const schema = @import("kw-secret-schema").kwatcher.protocol.secret;
pub const route = @import("route.zig");
pub const timers = @import("timers.zig");
pub const lifecycle = @import("lifecycle.zig");
pub const registry = @import("registry.zig");
pub const crypto = @import("crypto.zig");
pub const deps = @import("deps.zig");
pub const Config = @import("config.zig");

const amqp = @import("kw-amqp");
const cron = @import("kw-cron");
const core_lifecycle = @import("kw-core").lifecycle;
const client_registry = @import("../../client-registration/registry.zig");

/// Minimal context with just the fields our route templates reference.
/// The response route `secret.v0.{client.id}` resolves `client.id` against
/// the client-registration registry, so apps using the secret protocol
/// must also carry the client registration context field — in practice,
/// use both protocols.
pub const ProtocolContext = struct {
    client: client_registry = .{ .assigned_id = null, .state = .unregistered },
    secrets: registry = .{},
};

/// Protocol routes parsed with our minimal context — enough for template
/// resolution without needing the consumer's full Context.
const protocol_routes = amqp.From(route, ProtocolContext);

/// Type-erased scheduler built from only this protocol's publish routes.
/// Protocol route handlers can inject this type via DI.
pub const Scheduler = amqp.AmqpSchedulerShim(protocol_routes);

pub const SupportedKinds = enum {
    amqp,
    cron,
    internal,
};

pub fn supports(comptime kind: SupportedKinds) bool {
    return comptime kind == .amqp or kind == .cron or kind == .internal;
}

pub fn forKind(comptime Context: type, comptime kind: SupportedKinds) []const type {
    switch (kind) {
        .amqp => return amqp.From(route, Context),
        .cron => return cron.From(timers),
        .internal => return core_lifecycle.From(lifecycle),
    }
}

test "secret.get v0 wire shape" {
    const std = @import("std");
    const allocator = std.testing.allocator;
    const msg = schema.Secret.Get.V0{
        .scheme = "kw.sealed-box.v0",
        .kid = "abc123",
        .secret_identifier = "api/example",
        .client = .{ .id = "client-1", .version = "1.0.0", .name = "example" },
    };

    var allocating = std.Io.Writer.Allocating.init(allocator);
    defer allocating.deinit();
    var json = std.json.fmt(msg, .{});
    try json.format(&allocating.writer);
    const body = allocating.written();

    try std.testing.expect(std.mem.indexOf(u8, body, "\"schema_name\":\"secret.get\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"schema_version\":0") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"secret_identifier\":\"api/example\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"kid\":\"abc123\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"schema_name\":\"client\"") != null);
}
