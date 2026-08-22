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
const log = std.log.scoped(.advisory);

const base_schema = @import("kw-core").schema;

const Config = @import("config.zig");
const schema = @import("kw-advisory-schema").kwatcher.protocol.advisory;
const ClientRegistry = @import("../../client-registration/registry.zig");

/// The caller-supplied portion of an advisory.create body: everything
/// except client (injected) and timestamp_ms (stamped at publish).
/// Travels through the scheduler by reference — callers should pass
/// string literals or otherwise long-lived slices.
pub const CreateRequest = struct {
    advisory_key: []const u8,
    metadata: []const u8,
    title: []const u8,
    summary: ?[]const u8 = null,
    severity: schema.Severity,
    tags: @FieldType(schema.Advisory.Create.V1, "tags"),
    content: schema.Advisory.Content.V1,
    expiration: schema.Advisory.Expiration.Policy.V1,
};

/// The caller-supplied portion of an advisory.revoke body.
pub const RevokeRequest = struct {
    advisory_key: []const u8,
};

/// Broadcasts a new advisory — or an update to the outstanding advisory
/// with the same key — to any listening advisory hub. Fire-and-forget:
/// no response is expected on success or failure.
/// Recorded, unlike the secret routes: a secret request is derivable from
/// current state and can be dropped into the void and re-derived at will,
/// while an advisory is effectful — it carries data that may not be
/// recoverable from internal state once lost. The body carries only secret
/// *references*, never values; metadata is advisor-opaque, so advisors
/// putting sensitive data there own that risk.
pub fn @"publish:advisory-create amq.topic/advisory.create"(
    request: struct { CreateRequest },
    client_info: base_schema.ClientInfo,
    creg: *ClientRegistry,
    config: *Config,
) !base_schema.Message(schema.Advisory.Create.V1) {
    const req = request[0];

    log.info(
        "Issuing {t} advisory '{s}': {s}",
        .{ req.severity, req.advisory_key, req.title },
    );

    return .{
        .schema = .{
            .advisory_key = req.advisory_key,
            .metadata = req.metadata,
            .title = req.title,
            .summary = req.summary,
            .severity = req.severity,
            .tags = req.tags,
            .client = .{
                .id = creg.id(client_info),
                .name = client_info.name,
                .version = client_info.version,
            },
            .content = req.content,
            .timestamp_ms = @intCast(std.time.milliTimestamp()),
            .expiration = req.expiration,
        },
        .options = .{
            .expiration = config.create_message_expiration,
        },
    };
}

/// Broadcasts the revocation of this advisor's contribution to an
/// advisory. Fire-and-forget; whether the advisory disappears outright or
/// merely loses our entry is the hub's business (its expiration policy
/// requires ALL advisors to revoke before removal). Recorded for the same
/// reason as advisory-create: a revocation is effectful and not derivable
/// from current state.
pub fn @"publish:advisory-revoke amq.topic/advisory.revoke"(
    request: struct { RevokeRequest },
    client_info: base_schema.ClientInfo,
    creg: *ClientRegistry,
    config: *Config,
) !base_schema.Message(schema.Advisory.Revoke.V1) {
    const req = request[0];

    log.info("Revoking advisory '{s}'.", .{req.advisory_key});

    return .{
        .schema = .{
            .advisory_key = req.advisory_key,
            .client = .{
                .id = creg.id(client_info),
                .name = client_info.name,
                .version = client_info.version,
            },
            .timestamp_ms = @intCast(std.time.milliTimestamp()),
        },
        .options = .{
            .expiration = config.revoke_message_expiration,
        },
    };
}

/// Receives back an advisory that wasn't able to be routed. No advisory
/// hub is listening; the advisory is lost and re-issuing is the caller's
/// business. Nothing to do but say so.
pub fn @"unrouted:advisory-create"(body: schema.Advisory.Create.V1) !void {
    log.warn("No advisory hub is listening; advisory '{s}' was dropped.", .{body.advisory_key});
}

/// Receives back a revocation that wasn't able to be routed. With no hub
/// listening there is nothing holding the advisory either, so this is
/// benign — but say so for the record.
pub fn @"unrouted:advisory-revoke"(body: schema.Advisory.Revoke.V1) !void {
    log.warn("No advisory hub is listening; revocation of '{s}' was dropped.", .{body.advisory_key});
}
