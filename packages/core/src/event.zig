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
const klib = @import("klib");
const schema = @import("schema_companion.zig");
const dep_ctx = @import("dep/ctx.zig");
const DepCtx = dep_ctx.DepCtx;

pub const CorrelationID = @import("correlation.zig").CorrelationID;

/// Builds a predicate that tests whether an event id `e` falls within the
/// id-block bounds of event-type enum `T`.
pub fn genAccepts(comptime ET: type, comptime T: type) *const fn (ET) bool {
    const H = struct {
        pub fn accepts(e: ET) bool {
            const v = @intFromEnum(e);

            const bounds = comptime blk: {
                var min: u12 = std.math.maxInt(u12);
                var max: u12 = std.math.minInt(u12);
                for (@typeInfo(T).@"enum".fields) |f| {
                    if (min > f.value) min = f.value;
                    if (max < f.value) max = f.value;
                }

                break :blk .{ .min = min, .max = max };
            };

            return v >= bounds.min and v <= bounds.max;
        }
    };

    return &H.accepts;
}

/// The base internal events
pub const Base = enum(u12) {
    /// Does nothing.
    noop,
    /// Triggers a shutdown
    shutdown,
    /// Shuts down individual threads as they encounter it.
    /// Serves as a poison pill.
    shutdownImminent,
    /// Fired once by the server after all drivers are initialized.
    /// Fans out to the internal driver's lifecycle START routes.
    start,
    /// Carries a type-erased event the server records in place of this
    /// one, then discards. Pure transport — never recorded itself. This
    /// is how anything that runs outside the queued dispatch path (fan-out
    /// siblings, the *Immediate scheduler variants) still leaves a record
    /// backing its correlation span.
    record,
};

/// The type-erased payload of a `.record` event. `ptr` is a heap event of
/// the app's (unnameable) composed event type, allocated by the producer
/// with `allocator`; ownership rides the queue and the server frees it
/// after recording.
pub const RecordPayload = struct {
    ptr: *anyopaque,
    allocator: std.mem.Allocator,

    /// `.record` wrappers are transport and are never recorded, so this is
    /// never called at runtime — it exists so the recorder's serializer
    /// dispatch never instantiates ZON over the type-erased pointer.
    pub fn write(self: RecordPayload, w: *std.Io.Writer) !void {
        _ = self;
        try w.writeAll(".{}");
    }
};

/// The base internal event values.
pub const BaseValues = union(Base) {
    noop: struct {},
    shutdown: struct {},
    shutdownImminent: struct {},
    start: struct {},
    record: RecordPayload,
};

/// The properties that each event has.
pub const Properties = struct {
    /// FIXME: This should be removed maybe?
    attempts: u8 = 0,
    /// The correlation id of each event.
    correlation_id: CorrelationID = .unset,
};

/// Stamp the route's operation identity into the correlation id.
/// Comptime-known routes only. The client name and driver key are part of
/// the hash: route ids are only unique within one driver, so bare route
/// hashes collide across drivers (and across apps in consolidated traces).
pub fn stampRoute(
    inj: *DepCtx,
    comptime client: []const u8,
    comptime driver_key: []const u8,
    comptime route_id: []const u8,
) !Properties {
    return stampOp(inj, comptime CorrelationID.opHash(client, driver_key, route_id));
}

/// `stampRoute` for the rare runtime-known operation.
pub fn stampOp(inj: *DepCtx, op_id: u32) !Properties {
    const props = try inj.require(*Properties);
    if (props.correlation_id.isUnset()) {
        const user: u32 = if (inj.require(*schema.UserInfo)) |u|
            CorrelationID.hash(u.id)
        else |_|
            0;
        props.correlation_id = .newRoot(user, op_id);
    } else {
        props.correlation_id = props.correlation_id.hop(op_id);
    }
    return props.*;
}

/// A stack-pinned overlay scope carrying event `Properties` on top of an
/// existing context — the pool-worker equivalent of the server's per-event
/// PropCtx child container. Work dispatched off the queue onto a driver's
/// own pool (e.g. egress response handlers) runs in a scope compiled from
/// the hub, which has no event to take Properties from; overlaying the
/// originating event's stamped properties here lets those handlers require
/// `Properties`/`*Properties` — and thus continue the trace when they
/// schedule follow-up work — exactly like queued handlers.
pub const PropertiesScope = struct {
    props: Properties = .{},
    binder: [1]dep_ctx.StaticBinder = undefined,
    buf: [512]u8 = undefined,
    fba: std.heap.FixedBufferAllocator = undefined,
    ctx: DepCtx = undefined,

    /// Pinned init: `self` must not move afterwards (the context points
    /// into it). Layers `props` over `parent`; everything else falls
    /// through to the parent scope.
    pub fn initPinned(self: *PropertiesScope, parent: *DepCtx, props: Properties) !void {
        self.props = props;
        self.binder = .{.{ .ptr = @ptrCast(&self.props), .tag = "all" }};
        self.fba = std.heap.FixedBufferAllocator.init(&self.buf);
        var cache: dep_ctx.Cache = .{};
        try cache.put(self.fba.allocator(), klib.meta.typeId(Properties), .{ .static_ctx = 0 });
        try cache.put(self.fba.allocator(), klib.meta.typeId(*Properties), .{ .static_ctx = 0 });
        self.ctx = .{
            .parent = parent,
            .cache = cache,
            .static = &self.binder,
            .value = &.{},
        };
    }
};

/// Extended properties.
/// These contain the base properties + some useful metadata
/// for places that it cannot be easily obtained in (middleware)
pub const ExtendedProperties = klib.meta.MergeStructs(
    Properties,
    struct {
        /// FIXME: Perhaps this needs to be kind?
        type: []const u8,
        /// FIXME: Perhaps this should be key?
        driver: []const u8,
    },
);

/// Constructs the complete event type closure.
/// This type is not nameable in code at all.
/// If you need it you will have to obtain it from an existing event.
pub fn Event(EventType: type, EventValues: type) type {
    return struct {
        pub const ET = EventType;
        pub const EV = EventValues;
        event_type: EventType,
        event_data: EventValues,
        properties: Properties = .{},
    };
}

// Ref all decls
comptime {
    std.testing.refAllDeclsRecursive(@This());
    std.testing.refAllDeclsRecursive(Event(Base, BaseValues));
    _ = genAccepts(Base, Base);
}
