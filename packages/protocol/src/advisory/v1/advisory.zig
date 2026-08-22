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

pub const schema = @import("kw-advisory-schema").kwatcher.protocol.advisory;
pub const route = @import("route.zig");
pub const contract = @import("contract.zig");
pub const deps = @import("deps.zig");
pub const Config = @import("config.zig");

const amqp = @import("kw-amqp");

/// Stateless publish-only protocol: no route templates reference context
/// fields and no state lives on the context, so the minimal context is
/// empty.
pub const ProtocolContext = struct {};

/// Protocol routes parsed with our minimal context — enough for template
/// resolution without needing the consumer's full Context.
const protocol_routes = amqp.From(route, ProtocolContext);

/// Type-erased scheduler built from only this protocol's publish routes.
/// Apps inject this type via DI to issue and revoke advisories.
pub const Scheduler = amqp.AmqpSchedulerShim(protocol_routes);

pub const SupportedKinds = enum {
    amqp,
    cron,
    internal,
};

pub fn supports(comptime kind: SupportedKinds) bool {
    return comptime kind == .amqp;
}

pub fn forKind(comptime Context: type, comptime kind: SupportedKinds) []const type {
    switch (kind) {
        .amqp => return amqp.From(route, Context),
        // Guarded by supports(); never reached through protocol.use().
        .cron, .internal => return &.{},
    }
}

test "advisory.revoke v1 wire shape" {
    const std = @import("std");
    const allocator = std.testing.allocator;
    const msg = schema.Advisory.Revoke.V1{
        .advisory_key = "secret:wanted:koreader.api_key",
        .client = .{ .id = "client-1", .version = "1.0.0", .name = "example" },
        .timestamp_ms = 1755772800000,
    };

    var allocating = std.Io.Writer.Allocating.init(allocator);
    defer allocating.deinit();
    var json = std.json.fmt(msg, .{});
    try json.format(&allocating.writer);
    const body = allocating.written();

    try std.testing.expect(std.mem.indexOf(u8, body, "\"schema_name\":\"advisory.revoke\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"schema_version\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"advisory_key\":\"secret:wanted:koreader.api_key\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"schema_name\":\"client\"") != null);
}

test "advisory.create v1 wire shape" {
    const std = @import("std");
    const allocator = std.testing.allocator;

    var tags: @FieldType(schema.Advisory.Create.V1, "tags") = .{};
    defer tags.map.deinit(allocator);
    try tags.map.put(allocator, "env", "prod");

    const msg = schema.Advisory.Create.V1{
        .advisory_key = "secret:wanted:koreader.api_key",
        .metadata = "{}",
        .title = "Secret wanted",
        .summary = null,
        .severity = .error_,
        .tags = tags,
        .client = .{ .id = "client-1", .version = "1.0.0", .name = "example" },
        .content = .{
            .target = .{ .html = "<b>koreader.api_key is wanted</b>" },
            .auth_scheme = .{ .none = .{} },
        },
        .timestamp_ms = 1755772800000,
        .expiration = .{ .allow_dismissal = true, .allow_revocation = true, .ttl = 0 },
    };

    var allocating = std.Io.Writer.Allocating.init(allocator);
    defer allocating.deinit();
    var json = std.json.fmt(msg, .{});
    try json.format(&allocating.writer);
    const body = allocating.written();

    try std.testing.expect(std.mem.indexOf(u8, body, "\"schema_name\":\"advisory.create\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"schema_version\":1") != null);
    // The keyword-escaped Zig member (`error_`) must not leak to the wire.
    try std.testing.expect(std.mem.indexOf(u8, body, "\"severity\":\"error\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"tags\":{\"env\":\"prod\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"target\":{\"html\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"auth_scheme\":{\"none\":{}}") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"schema_name\":\"client\"") != null);
}
