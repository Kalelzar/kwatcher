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
const ProtocolConfig = @import("config.zig");
const Registry = @import("registry.zig");
const Scheduler = @import("client_registration.zig").Scheduler;

const Drivers = @import("kw-core").driver.Drivers;

const resolver = @import("kw-core").resolver;
const DepCtx = @import("kw-core").deps.DepCtx;

const amqp = @import("kw-amqp");

const base_schema = @import("kw-core").schema;
const MetricClientId = @import("kw-core").metric_identity.ClientIdSource;
const Origin = @import("kw-core").Origin;

pub fn ClientInfoCtx(comptime Context: type) type {
    const ContextResolver = resolver.Resolver(Context);
    return struct {
        pub fn metricsClientIdFac(inj: *DepCtx, context: *Context) !MetricClientId {
            const reg = try ContextResolver.resolveRef(inj, "client", context);
            return .{ .live = .{ .owner = reg, .copy = Registry.copyMetricsId } };
        }

        /// What our messages are recognized by when they come back. It's
        /// the placeholder even after the ack: that one never changes, so
        /// neither do the bindings to our dead letters.
        pub fn originFac(inj: *DepCtx, context: *Context, base: base_schema.Client.V1, io: std.Io) !Origin {
            const reg = try ContextResolver.resolveRef(inj, "client", context);
            return .{ .id = reg.placeholder(io, base.name) };
        }

        /// ClientInfo that respects the registry-assigned id. Pre-ack it
        /// falls back to the registry's unique fixed-width placeholder
        /// ("anon_{name}_{hex}", generated once per registry), which keeps
        /// the announce reply_to and the `client.ack.{client.id}` consumer
        /// binding in agreement in every state without colliding with
        /// other unregistered clients.
        /// NOTE: `id` aliases registry-owned memory that is freed and
        /// replaced on re-ack (same lifetime `Registry.id()` already had).
        pub fn clientInfoFac(inj: *DepCtx, context: *Context, base: base_schema.Client.V1) !base_schema.ClientInfo {
            const reg = try ContextResolver.resolveRef(inj, "client", context);
            return .{
                .id = reg.assigned_id orelse reg.placeholder(try inj.require(std.Io), base.name),
                .name = base.name,
                .version = base.version,
            };
        }
    };
}

pub fn Static(comptime Context: type, comptime Config: type) type {
    const path = "protocols.client_registration";
    const ConfigResolver = resolver.Resolver(Config);
    const ContextResolver = resolver.Resolver(Context);
    return struct {
        pub fn protocolConfigFac(inj: *DepCtx, config: *Config) !*ProtocolConfig {
            return ConfigResolver.resolveRef(inj, path, config);
        }

        pub fn contextResolverFac(inj: *DepCtx, context: *Context) !*Registry {
            return ContextResolver.resolveRef(inj, "client", context);
        }
    };
}

pub fn default(comptime drv: Drivers, comptime Context: type) type {
    return struct {
        pub fn value(
            comptime category: anytype,
            dephub: anytype,
            comptime Config: type,
            allocator: @import("kw-core").mem.TaggedAllocator,
        ) Return(
            category,
            Config,
            @TypeOf(dephub),
        ) {
            _ = allocator;
            const drk: drv.DriverKeys() = category;
            const Shim = amqp.BridgeShimCtx(
                Scheduler,
                drv.Schedulers()[@backingInt(drk)],
            );
            const H = struct {
                var fixme_move_elsewhere_cache = Static(Context, Config){};
                var shim = Shim{};
                var client_info = ClientInfoCtx(Context){};
            };

            // The ClientInfo context goes on .all: app routes on other
            // drivers read the client identity too, and last-one-wins lets
            // it override any placeholder registered earlier.
            return dephub.static(category, &H.fixme_move_elsewhere_cache)
                .static(.all, &H.shim)
                .static(.all, &H.client_info);
        }

        pub fn Return(
            comptime category: anytype,
            comptime Config: type,
            comptime DH: type,
        ) type {
            const drk: drv.DriverKeys() = category;
            const Shim = amqp.BridgeShimCtx(
                Scheduler,
                drv.Schedulers()[@backingInt(drk)],
            );
            return DH.Static(category, *Static(Context, Config))
                .Static(.all, *Shim)
                .Static(.all, *ClientInfoCtx(Context));
        }
    };
}
