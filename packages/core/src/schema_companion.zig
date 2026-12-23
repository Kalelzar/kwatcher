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

//! The standard schemas defined for kwatcher clients.
//!
//! Handwritten companion to the zettel-generated schemas (see `schema/`):
//! the transport framework and the allocator-owning models stay native,
//! while the wire schemas and pure models are re-exported from the
//! generated `kw-core-schema` module so `@import("kw-core").schema.X`
//! keeps working unchanged.
//FIXME: Ideally this file is completely unnecessary and all of this can exist in zettel code.
const std = @import("std");
const metac = @import("utils/meta_compat.zig");

const klib = @import("klib");
const meta = klib.meta;

const gen = @import("kw-core-schema");
const core = gen.kwatcher.core;

// --- zettel-generated surface ---------------------------------------------

pub const Context = gen.Context;
pub const ZettelError = gen.ZettelError;

/// The User schema namespace.
pub const User = core.User;

/// The Client schema namespace.
pub const Client = core.Client;

/// The Metrics schema namespace.
pub const Metrics = core.Metrics;

/// A client-side model for the Client-schema namespace, with generated
/// `v1`/`v2`/`fromV1`/`fromV2` conversion helpers.
pub const ClientInfo = core.ClientInfo;

// --- transport framework ---------------------------------------------------

/// The wire encoding of a message payload.
pub const Encoding = enum { json, zpack };

pub const content_type_json = "application/json";
pub const content_type_zpack = "application/zpack";

/// Message options that can be configured from a publishing route (publish/reply)
pub const ConfigurableMessageOptions = struct {
    /// An optional route to which the consumer is expected to respond to.
    reply_to: ?[]const u8 = null,

    /// The correlation id of the message. If left null it will be auto-generated.
    correlation_id: ?[]const u8 = null,

    /// An optional expiration timer for the message.
    expiration: ?u64 = null,

    /// The wire encoding of the payload. Left null, the driver picks:
    /// zpack for schema types that support it, JSON otherwise.
    encoding: ?Encoding = null,
};

/// Message options including non-configurable options defined by the framework.
pub const MessageOptions = meta.MergeStructs(ConfigurableMessageOptions, struct {
    /// The routing key with which to publish the message.
    routing_key: []const u8,

    /// The exchange to which to publish the message.
    exchange: []const u8,

    /// Whether to include the message in recordings.
    norecord: bool,

    /// The publisher key of the message
    publisher_key: []const u8,

    /// The content type of the serialized body.
    content_type: []const u8 = content_type_json,

    /// The message is a replay of a recorded publish. Transports flag it out
    /// of band, so the correlation id is delivered exactly as recorded
    /// (including absent or non-CorrelationID ids).
    replay: bool = false,
});

/// A message with configurable options that can be returned from a publishing route.
pub fn Message(comptime SchemaT: type) type {
    return struct {
        /// The body of the message.
        schema: SchemaT,

        /// The configurable options of the message.
        options: ConfigurableMessageOptions,

        /// Prepares the message for sending.
        pub fn prepare(self: *const Message(SchemaT), allocator: std.mem.Allocator) !SendMessage {
            var allocating = std.Io.Writer.Allocating.init(allocator);
            var json = std.json.fmt(self.schema, .{});
            try json.format(&allocating.writer);

            var opts: MessageOptions = undefined;
            opts.reply_to = self.options.reply_to;
            opts.correlation_id = self.options.correlation_id;
            opts.expiration = self.options.expiration;
            opts.content_type = content_type_json;
            opts.replay = false;

            const body = try allocating.toOwnedSlice();
            return .{
                .body = body,
                .options = opts,
            };
        }
    };
}

/// A message prepared for sending.
pub const SendMessage = struct {
    /// The body of the message.
    body: []const u8,

    /// The options configured for the message including framework-provided options.
    options: MessageOptions,
};

/// A helper for easily creating a valid schema model.
fn SchemaUtils(comptime version: u32, comptime name: []const u8) type {
    return struct {
        /// The version of the schema.
        schema_version: u32 = version,

        /// The name of the schema
        schema_name: []const u8 = name,
    };
}

/// A schema object with a version, name and additional fields.
pub fn Schema(comptime version: u32, comptime name: []const u8, comptime T: type) type {
    return meta.MergeStructs(SchemaUtils(version, name), T);
}

// --- allocator-owning models -----------------------------------------------

/// A client-side model for the User-schema namespace.
/// It follows the latest schema version and has helpers
/// to convert to any other known schema version.
pub const UserInfo = struct {
    /// The name of the current host.
    hostname: []const u8,
    /// The name of the current user.
    username: []const u8,
    /// An id that can be used to identify the user.
    id: []const u8,

    /// An allocator that owns the user info.
    allocator: std.mem.Allocator,

    /// Initializes a new user with an id override from the user configuration.
    pub fn init(allocator: std.mem.Allocator, id_override: ?[]const u8) !UserInfo {
        const hostname = try klib.host.hostname(allocator);
        const username = try klib.host.username(allocator);

        const id = if (id_override) |id|
            try allocator.dupe(u8, id)
        else
            try allocator.print("{s}@{s}", .{ username, hostname });

        return .{
            .hostname = hostname,
            .username = username,
            .id = id,
            .allocator = allocator,
        };
    }

    /// Deinitializes the stored user data.
    pub fn deinit(self: *UserInfo) void {
        self.allocator.free(self.hostname);
        self.allocator.free(self.username);
        self.allocator.free(self.id);
    }

    /// Converts a user info to a User.V1 compatible schema.
    pub fn v1(self: *const UserInfo) User.V1 {
        return .{
            .username = self.username,
            .hostname = self.hostname,
            .id = self.id,
        };
    }

    /// Converts from a User.V1 compatible schema.
    pub fn fromV1(allocator: std.mem.Allocator, sch: *const User.V1) !UserInfo {
        return .{
            .username = try allocator.dupe(u8, sch.username),
            .hostname = try allocator.dupe(u8, sch.hostname),
            .id = try allocator.dupe(u8, sch.id),
            .allocator = allocator,
        };
    }
};

test "UserInfo.deinit frees what init allocated" {
    var named = try UserInfo.init(std.testing.allocator, null);
    defer named.deinit();
    try std.testing.expect(std.mem.endsWith(u8, named.id, named.hostname));
    var given = try UserInfo.init(std.testing.allocator, "me");
    defer given.deinit();
    try std.testing.expectEqualStrings("me", given.id);
}

// --- native-only generic schemas (until parametric schemas land) -----------

/// The Heartbeat schema namespace.
pub const Heartbeat = struct {
    /// The Heartbeat.V1 schema with a customizable prop schema.
    pub fn V1(Props: type) type {
        return Schema(
            1,
            "heartbeat",
            struct {
                /// The time at the time of publishing
                timestamp: i64,
                /// The name of the event associated with the heartbeat.
                /// See props for more information.
                event: []const u8,
                /// A User.V1 compatible object.
                user: User.V1,
                /// A Client.V1 compatible object.
                client: Client.V1,
                /// A custom schema specific to the event type.
                properties: Props,
            },
        );
    }
};

// Ref all decls
comptime {
    metac.refAllDeclsRecursive(@This());
    const S = Schema(1, "ref", struct { value: u64 });
    metac.refAllDeclsRecursive(S);
    metac.refAllDeclsRecursive(Message(S));
}

test "metrics as kwatcher v1 clients send them" {
    // The handwritten Metrics.V1 of kwatcher v1, field by field.
    const sent =
        \\{"timestamp":1798008208,
        \\"client":{"version":"0.1.0","name":"daemon","schema_version":1,"schema_name":"client"},
        \\"user":{"hostname":"pi-pursuit","username":"kwatcher","id":"","schema_version":1,"schema_name":"user"},
        \\"metrics":"kwatcher_total_memory_bytes 1\n","schema_version":1,"schema_name":"metrics"}
    ;
    const parsed = try std.json.parseFromSlice(Metrics.V1, std.testing.allocator, sent, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(1798008208, parsed.value.timestamp);
    try std.testing.expectEqualStrings("daemon", parsed.value.client.name);
    try std.testing.expectEqualStrings("pi-pursuit", parsed.value.user.hostname);
    try std.testing.expectEqualStrings("kwatcher_total_memory_bytes 1\n", parsed.value.metrics);
}
