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

//! PROVIDE caching: every successful completion of a `PROVIDE` simple route
//! replaces the cached, deep-copied response; consumers inject
//! `client.Provided(T)` as an ordinary dependency argument. Before the first
//! successful fetch the dependency cannot be actualized (same failure mode
//! as an AMQP provide that has never consumed) — warm it at startup or via
//! a cron schedule.
//!
//! Mirrors the AMQP provide chain (memory cache container per route, deep
//! copy via a ZON round-trip into a pooled sub-allocator), with the cache
//! container keyed by the *driver key* so two drivers providing the same
//! schema type get distinct containers.

const std = @import("std");
const core = @import("kw-core");
const dep = core.deps;
const cache = @import("kw-cache");

const log = std.log.scoped(.http_client);

/// The freshest fetched copy of a PROVIDE route's response.
pub fn Provided(comptime T: type) type {
    return struct {
        /// The deep-copied response value.
        value: T,
        /// ms timestamp of the fetch that produced it.
        fetched_at: i64,
        /// The pooled sub-allocator owning the copy.
        allocator: std.mem.Allocator,

        pub fn deinit(self: *@This(), pool: *core.mem.PoolAllocator) void {
            pool.reset(self.allocator) catch {};
        }
    };
}

/// The cache's invariant machinery requires at least one component; a
/// PROVIDE route has a single cacheable value, so the invariant is one
/// constant slot (keyed caching over real captures is future work).
const single_slot: []const type = &.{u64};
const slot: struct { u64 } = .{0};

/// Replace the cached value for `Schema` with a durable deep copy of
/// `value` (which typically lives in the request's scope arena). `scratch`
/// is scope-lived and only used for the ZON round-trip.
pub fn store(
    comptime Schema: type,
    inj: *dep.DepCtx,
    value: Schema,
    scratch: std.mem.Allocator,
) !void {
    const cch = try inj.require(cache.Cache(Provided(Schema)));
    const palloc = try inj.require(*core.mem.PoolAllocator);

    var wr = std.Io.Writer.Allocating.init(scratch);
    try std.zon.stringify.serialize(value, .{}, &wr.writer);

    const tiny_allocator = if (cch.get(slot)) |old|
        try palloc.recycle(old.allocator)
    else |_|
        try palloc.suballocator();
    if (core.event.currentOperation(inj)) |operation|
        try palloc.identify(tiny_allocator, operation);

    var zon_diag: std.zon.parse.Diagnostics = undefined;
    const copy = try std.zon.parse.fromSlice(Schema, .{
        .gpa = tiny_allocator,
        .arena = tiny_allocator,
        .source = try wr.toOwnedSliceSentinel(0),
        .diagnostics = &zon_diag,
    });

    _ = try cch.push(.{
        .value = copy,
        .fetched_at = std.Io.Clock.real.now(try inj.require(std.Io)).toMilliseconds(),
        .allocator = tiny_allocator,
    }, slot);
}

fn EnsureProvider(comptime key: @EnumLiteral(), comptime Schema: type) type {
    return struct {
        const Container = cache.context.memory.Container(
            cache.context.memory.Cache(Provided(Schema), single_slot)
                .key(key)
                .evict(.none)
                .residency(.{ .unlimited = {} })
                .expiration(.{ .unlimited = {} }),
            "http_client:" ++ @tagName(key) ++ ":cache:" ++ @typeName(Schema),
        );

        /// Lets consumers inject `client.Provided(T)` directly instead of
        /// going through the cache interface by hand.
        const Facade = struct {
            pub fn provided(inj: *dep.DepCtx) !Provided(Schema) {
                const cch = try inj.require(cache.Cache(Provided(Schema)));
                return cch.get(slot);
            }
        };

        pub fn apply(
            dephub: anytype,
            comptime category: anytype,
            allocator: core.mem.TaggedAllocator,
            comptime Config: type,
        ) Return(category, Config, @TypeOf(dephub)) {
            _ = allocator;
            const H = struct {
                var container = Container{};
                var facade = Facade{};
            };
            return dephub.static(category, &H.container).static(category, &H.facade);
        }

        pub fn Return(comptime category: anytype, comptime Config: type, comptime DH: type) type {
            _ = Config;
            return DH.Static(category, *Container).Static(category, *Facade);
        }
    };
}

/// The driver's `DependencyContext`: one cache container + injection facade
/// per PROVIDE route, auto-applied at `.all` by the DepHub.
pub fn ProvideAll(comptime key: @EnumLiteral(), comptime Schemas: []const type) type {
    return struct {
        fn applyNext(
            dephub: anytype,
            comptime category: anytype,
            allocator: core.mem.TaggedAllocator,
            comptime i: comptime_int,
        ) ReturnNext(category, @TypeOf(dephub), i) {
            if (comptime i >= Schemas.len) {
                return dephub;
            } else {
                const C = EnsureProvider(key, Schemas[i]);
                return applyNext(
                    C.apply(dephub, category, allocator, void),
                    category,
                    allocator,
                    i + 1,
                );
            }
        }

        pub fn apply(
            dephub: anytype,
            comptime category: anytype,
            allocator: core.mem.TaggedAllocator,
            comptime Config: type,
        ) Return(category, Config, @TypeOf(dephub)) {
            return applyNext(dephub, category, allocator, 0);
        }

        fn ReturnNext(comptime category: anytype, comptime DH: type, comptime i: comptime_int) type {
            if (comptime i >= Schemas.len) {
                return DH;
            } else {
                const C = EnsureProvider(key, Schemas[i]);
                return ReturnNext(category, C.Return(category, void, DH), i + 1);
            }
        }

        pub fn Return(comptime category: anytype, comptime Config: type, comptime DH: type) type {
            _ = Config;
            return ReturnNext(category, DH, 0);
        }
    };
}
