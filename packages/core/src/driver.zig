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
const mem = @import("mem/mem.zig");
const meta = @import("utils/meta.zig");
const event = @import("event.zig");
const Internal = @import("scheduler.zig").Internal;
const InternalDriver = @import("scheduler.zig").InternalDriver;

/// The driver registry that constructs much of the type machinery related to drivers.
/// This is *comptime* only. You may not extend the list of drivers and/or routes at runtime.
pub const Drivers = struct {
    /// The start of the user-assignable event block.
    /// The first 100 slots are reserved for the framework.
    block_start: u12 = 100,
    drivers: []const type,
    /// The application's client name (see `schema.Client`). Part of every
    /// route's operation-id hash, so it must be set (via `client`) before
    /// the handlers are constructed.
    client_name: ?[]const u8 = null,

    pub fn new() Drivers {
        return .{
            .drivers = &.{Internal},
        };
    }

    /// Declare the application's client identity. Required before
    /// `Handlers` (and thus the server) can be built: the client name is
    /// hashed into every operation id so that traces from different apps
    /// never collide. Accepts anything with a `.name` field
    /// (e.g. `schema.Client.V1`).
    pub fn client(comptime self: Drivers, comptime clinfo: anytype) Drivers {
        return .{
            .block_start = self.block_start,
            .drivers = self.drivers,
            .client_name = clinfo.name,
        };
    }

    /// Merge lifecycle route containers (see `lifecycle.zig`) into the
    /// always-seeded internal driver. Callable anywhere in the chain and
    /// more than once; routes accumulate — which is how apps compose
    /// containers exported by library packages.
    /// Note: a lifecycle route requiring an unregistered dependency
    /// surfaces through `Deps.verify()` with the usual (unhelpful)
    /// merged-dependency error, not at the route itself.
    pub fn lifecycle(comptime self: Drivers, comptime routes: []const type) Drivers {
        return .{
            .block_start = self.block_start,
            .drivers = &[_]type{InternalDriver(self.drivers[0].Routes ++ routes)} ++ self.drivers[1..],
            .client_name = self.client_name,
        };
    }

    /// Get a driver by key.
    pub fn get(comptime self: Drivers, comptime key: DriverKeys(self)) type {
        return comptime self.drivers[@intFromEnum(key)];
    }

    /// Registers a new driver into the registry.
    /// Ensures the event block does not overlap with other drivers.
    // FIXME: This should probably just be `register'. What is a handler in this context?
    pub fn registerHandler(comptime self: Drivers, comptime HT: anytype) Drivers {
        const T = HT(self.block_start);
        const next_start = T.__block_end();
        return .{
            .block_start = next_start,
            .drivers = self.drivers ++ .{T},
            .client_name = self.client_name,
        };
    }

    pub inline fn last(comptime self: Drivers) u12 {
        return self.block_start;
    }

    /// Constructs an enum of all events registered in the driver.
    /// Event names are auto-prefixed with the driver key name so that
    /// they never conflict (names have to be unique).
    pub fn EventList(comptime self: Drivers) type {
        comptime {
            var defs: [self.last() - 100 + meta.count(event.Base)]std.builtin.Type.EnumField = undefined;
            var i: u64 = 0;

            for (self.drivers) |D| {
                const DriverBlock = D.EventType;
                const ti = @typeInfo(DriverBlock);
                switch (ti) {
                    .@"enum" => |e| {
                        if (!e.is_exhaustive) @compileError("EventType must be exhaustive!");
                        for (e.fields) |f| {
                            if (D.key != .internal) {
                                defs[i] = .{
                                    .value = f.value,
                                    .name = @tagName(D.key) ++ "_" ++ f.name,
                                };
                            } else {
                                defs[i] = f;
                            }

                            i += 1;
                        }
                    },
                    else => @compileError("Expected EventType to be an enum. Odd that."),
                }
            }

            const list = @Type(.{
                .@"enum" = .{
                    .decls = &.{},
                    .fields = &defs,
                    .is_exhaustive = true,
                    .tag_type = meta.UIntShrink(self.last()),
                },
            });

            return list;
        }
    }

    /// Constructs the complete event payload union.
    /// Each member of this union is the driver key with their own event payload
    /// which is typically also a union.
    pub fn EventValues(comptime self: Drivers) type {
        var value: [self.drivers.len]std.builtin.Type.UnionField = undefined;

        inline for (self.drivers, 0..) |D, i| {
            const name: [:0]const u8 = @tagName(D.key);
            value[i] = std.builtin.Type.UnionField{
                .alignment = @alignOf(D.EventValues),
                .name = name,
                .type = D.EventValues,
            };
        }

        const values = @Type(.{ .@"union" = .{
            .decls = &.{},
            .fields = &value,
            .layout = .auto,
            .tag_type = self.EventValueKeys(),
        } });

        return values;
    }

    fn SchedulerMapImpl(comptime DriverEnum: type, comptime Schs: []const type) *const fn (comptime DriverEnum) type {
        const H = struct {
            const SchedulerTypes = Schs;

            pub fn Get(comptime key: DriverEnum) type {
                return SchedulerTypes[@intFromEnum(key)];
            }
        };

        return H.Get;
    }

    /// Get a bag of all schedulers for the drivers.
    /// Indexable by driver key.
    /// DO NOT ATTEMPT TO PUT ANY OF THE HELD TYPES IN ARGUMENT LISTS OR RETURN TYPES.
    /// If you need any in a route 'require()' it from a DepCtx.
    /// If you are in library code and cannot reach this type, drivers may provide a shim for you.
    pub fn SchedulerMap(comptime self: Drivers) *const fn (comptime self.DriverKeys()) type {
        return SchedulerMapImpl(self.DriverKeys(), &self.Schedulers());
    }

    /// A dependency context that constructs a scheduler per driver.
    pub fn SchedulerCtx(comptime self: Drivers) [self.drivers.len]type {
        const Ss = self.Schedulers();
        var res: [self.drivers.len]type = undefined;
        inline for (Ss, 0..) |S, i| {
            res[i] = struct {
                scheduler: ?S = null,
                pub fn schedulerFac(fac: *@This()) S {
                    return fac.scheduler.?;
                }
            };
        }
        return res;
    }

    /// The keys of all drivers as an enum.
    pub fn DriverKeys(comptime self: Drivers) type {
        var value: [self.drivers.len]std.builtin.Type.EnumField = undefined;
        inline for (self.drivers, 0..) |D, i| {
            const name: [:0]const u8 = @tagName(D.key);
            value[i] = std.builtin.Type.EnumField{
                .name = name,
                .value = i,
            };
        }

        const values = @Type(.{
            .@"enum" = .{
                .decls = &.{},
                .fields = &value,
                .is_exhaustive = true,
                .tag_type = meta.UIntShrink(value.len - 1),
            },
        });

        return values;
    }

    // FIXMe: I think I may be blind but this looks to be byte-identical with DriverKeys?
    pub fn EventValueKeys(comptime self: Drivers) type {
        var value: [self.drivers.len]std.builtin.Type.EnumField = undefined;

        inline for (self.drivers, 0..) |D, i| {
            const name: [:0]const u8 = @tagName(D.key);
            value[i] = std.builtin.Type.EnumField{
                .name = name,
                .value = i,
            };
        }

        const values = @Type(.{
            .@"enum" = .{
                .decls = &.{},
                .fields = &value,
                .is_exhaustive = true,
                .tag_type = meta.UIntShrink(value.len - 1),
            },
        });

        return values;
    }

    /// Gets a struct of all config types registered by drivers.
    /// Keyed by driver key.
    pub fn DriverConfig(comptime self: Drivers) type {
        var value: [self.drivers.len]std.builtin.Type.StructField = undefined;
        var added = 0;
        inline for (self.drivers) |D| {
            if (@hasDecl(D, "ConfigType")) {
                defer added = added + 1;
                const name: [:0]const u8 = @tagName(D.key);
                value[added] = std.builtin.Type.StructField{
                    .alignment = @alignOf(D.ConfigType),
                    .name = name,
                    .type = D.ConfigType,
                    .default_value_ptr = null,
                    .is_comptime = false,
                };
            }
        }

        const values = @Type(.{ .@"struct" = .{
            .decls = &.{},
            .fields = value[0..added],
            .layout = .auto,
            .is_tuple = false,
            .backing_integer = null,
        } });

        return values;
    }

    /// Get a list of all schedulers.
    /// You probably want SchedulerMap.
    pub fn Schedulers(comptime self: Drivers) [self.drivers.len]type {
        var schedulers: [self.drivers.len]type = undefined;
        const hs = self.Handlers(self.EventList(), self.EventValues());
        for (hs, 0..) |H, i| {
            schedulers[i] = H.Scheduler;
        }
        return schedulers;
    }

    /// Construct the actual handlers from the comptime driver.
    /// This freezes the event types and lets the drivers actually know the type.
    // TODO: This needs to accept a DepHub
    pub fn Handlers(comptime self: Drivers, comptime ET: type, comptime EV: type) [self.drivers.len]type {
        const client_name = self.client_name orelse @compileError(
            "The driver registry has no client identity: call .client(...) on it " ++
                "(the client name is part of every route's operation-id hash).",
        );
        var handlers: [self.drivers.len]type = undefined;
        for (self.drivers, 0..) |D, i| {
            handlers[i] = D.Yield(ET, EV, client_name);
        }
        return handlers;
    }

    /// Initialize the handlers of each driver.
    /// DI-enabled. Any parameters of their init function is filled in by their category injector
    /// but only for the .static lifetime. A `TaggedAllocator` parameter receives `<kind>:<key>:init`.
    pub fn initAll(comptime self: Drivers, allocator: std.mem.Allocator, deps: anytype, comptime ET: type, comptime EV: type) !std.meta.Tuple(&self.Handlers(ET, EV)) {
        const Hs = self.Handlers(ET, EV);
        const Deps = @TypeOf(deps.*);

        var handlers: std.meta.Tuple(&Hs) = undefined;

        inline for (Hs, self.drivers, 0..) |H, D, i| {
            var inj_ctx = try deps.compile(D.key, .static, allocator);
            try deps.prepare(&inj_ctx, D.key, .static, allocator);
            try deps.actualize(D.key, .static, &inj_ctx);
            defer Deps.deactualize(&inj_ctx, D.key, .static);
            defer Deps.reset(&inj_ctx, D.key, .static, allocator);

            var args: std.meta.ArgsTuple(@TypeOf(H.init)) = undefined;
            inline for (0..args.len) |arg| {
                const T = @TypeOf(args[arg]);
                if (T == std.mem.Allocator) {
                    @compileError("driver '" ++ @tagName(D.key) ++ "' init: take a kw-core mem.TaggedAllocator instead of std.mem.Allocator");
                }
                args[arg] = if (T == mem.TaggedAllocator)
                    try (try inj_ctx.require(*mem.PersistentAllocator)).suballocator(@tagName(D.kind) ++ ":" ++ @tagName(D.key) ++ ":init")
                else
                    try inj_ctx.require(T);
            }
            handlers[i] = if (@typeInfo(@TypeOf(@call(.auto, H.init, args))) == .error_union)
                try @call(.auto, H.init, args)
            else
                @call(.auto, H.init, args);
        }

        return handlers;
    }
};

/// Asserts that a driver is a driver.
/// FIXME: Probably not exhaustive.
pub fn AssertDriver(comptime Drv: anytype, comptime expected_key: @Type(.enum_literal)) void {
    const DrvT = @TypeOf(Drv.*);
    const drv_ti: std.builtin.Type = @typeInfo(DrvT);
    switch (drv_ti) {
        .@"fn" => |f| {
            const first: std.builtin.Type.Fn.Param = f.params[0];
            if (comptime first.type != u12) {
                @compileError("Expected first parameter to be a comptime u12: Is " ++ @typeName(first.type.?));
            }
        },
        inline else => |_, t| @compileError("Expected driver builder to be a comptime function accepting a block as the first parameter. Got: " ++ @tagName(t)),
    }

    const Builder = Drv(0);

    if (comptime !@hasDecl(Builder, "__block_end")) {
        @compileError("Missing function declaration on builder: __block_end");
    }

    if (comptime !@hasDecl(Builder, "EventType")) {
        @compileError("Missing type declaration on builder: EventType");
    }

    const EType = Builder.EventType;
    if (comptime @typeInfo(EType) != .@"enum") {
        @compileError("Expected EventType to be an enum");
    }

    if (comptime !@hasDecl(Builder, "EventValues")) {
        @compileError("Missing type declaration on builder: EventValues");
    }

    const EValues = Builder.EventValues;
    if (comptime @typeInfo(EValues) != .@"union") {
        @compileError("Expected EventValues to be a union");
    }

    if (comptime !@hasDecl(Builder, "key")) {
        @compileError("Missing const declaration on builder: key");
    }

    const driver_key = Builder.key;
    if (comptime driver_key != expected_key) {
        @compileError("Expected driver key to match the key from the builder");
    }

    if (comptime !@hasDecl(Builder, "jobs")) {
        @compileError("Missing const declaration on builder: jobs");
    }

    if (comptime !@hasDecl(Builder, "Yield")) {
        @compileError("Missing function declaration on builder: Yield");
    }

    if (comptime @hasDecl(Builder, "ConfigType")) {
        if (comptime @typeInfo(Builder.ConfigType) != .@"struct") {
            @compileError("Expected ConfigType to be a struct: Is " ++ @typeName(Builder.ConfigType));
        }
    }

    const Handler = Builder.Yield(Builder.EventType, Builder.EventValues, "test");

    inline for (.{
        "Scheduler",
        "accepts",
        "init",
        "deinit",
        "bind",
        "scheduler",
        "watch",
        "stop",
        "handle",
    }) |decl| {
        if (comptime !@hasDecl(Handler, decl)) {
            @compileError("Missing declaration on handler: " ++ decl);
        }
    }

    if (comptime @TypeOf(Handler.Scheduler) != type) {
        @compileError("Expected Scheduler to be a type");
    }
}

// Ref all decls — the Drivers builder methods are generic on a `comptime self`
// and are exercised by the driver packages; this covers the non-generic surface.
comptime {
    std.testing.refAllDeclsRecursive(@This());
}
